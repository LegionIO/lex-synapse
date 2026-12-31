# frozen_string_literal: true

require 'legion/extensions/synapse/helpers/challenge'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        # A forecast concerns one independent delivery. Its grade describes
        # the prediction, even if a later task has since ended the streak.
        class WorkflowForecast
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def self.question(**)
            { action: 'verify_next_delivery', prediction: 'failed' }
          end

          def initialize(review:, proposal:, **)
            @review = review
            @proposal = proposal
            @inputs = json_load(proposal[:inputs]) if proposal[:inputs].is_a?(String)
            @output = json_load(proposal[:output]) if proposal[:output].is_a?(String)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_workflow_forecast, proposal_id: proposal[:id])
          end

          def resolve(**)
            vote = workflow_vote
            return false unless vote && vote.outcome.nil? && vote.resolved_at.nil? && @proposal[:status] == 'pending'
            return false unless forecast? && !@output.key?(:observation) && @review.issuing_review?(inputs: @inputs)

            signal = delivery
            signal && record_grade(signal: signal, vote: vote)
          end

          def projection(include_reviews:, **)
            result = { proposal_id: @proposal[:id] }
            vote = workflow_vote
            return result unless vote

            result[:challenge_id] = vote.id
            result[:challenge_verdict] = vote.verdict if include_reviews
            if vote.resolved_at && Legion::Extensions::Synapse::Helpers::Challenge::VALID_OUTCOMES.include?(vote.outcome)
              result[:challenge_outcome] = vote.outcome
            end
            return result unless forecast?

            result[:predicted_outcome] = @output[:prediction]
            result[:observed_outcome] = observed_outcome(vote: vote) if result[:challenge_outcome]
            result.compact
          end

          private

          def workflow_vote
            return unless @proposal[:proposal_type] == 'workflow_review' && @proposal[:challenge_state] == 'review_only' && @proposal[:trigger] == 'proactive'

            votes = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(proposal_id: @proposal[:id], challenger_type: 'workflow').limit(2).all
            votes.first if votes.one? && votes.first.verdict == 'support'
          end

          def forecast?
            return false unless @inputs.is_a?(Hash) && @inputs[:episode_signal_id] == @proposal[:signal_id] && @inputs[:synapse_id] == @proposal[:synapse_id]

            @output.is_a?(Hash) && @output.except(:observation) == self.class.question
          end

          def delivery(signal_id: nil)
            signals = Sequel[:synapse_signals]
            tasks = Sequel[:tasks]
            rows = @review.observations(tenant_id: @inputs[:tenant_id], repository: @inputs[:repository])
                          .where(signals[:synapse_id] => @proposal[:synapse_id], Sequel[:synapses][:version] => @inputs.fetch(:version),
                                 tasks[:relationship_id] => @inputs.fetch(:relationship_id),
                                 signals[:target_runner_class] => @inputs.fetch(:runner_class), signals[:target_function] => @inputs.fetch(:function))
                          .where(signals[:id] > @inputs.fetch(:through_signal_id)).exclude(signals[:task_id] => @inputs.fetch(:task_ids))
            rows = rows.where(tasks[:id] > @inputs[:after_task_id]).where(tasks[:parent_id] > @inputs[:after_task_id]) if @inputs.key?(:after_task_id)
            rows = rows.where(signals[:id] => signal_id) if signal_id

            after_signal_id = @inputs.fetch(:through_signal_id)
            last_signal_id = rows.max(signals[:id])
            page_limit = settings[:workflow_review][:history_limit]
            # New arrivals belong to the next pass, even when their observation
            # timestamp falls inside this review's existing time window.
            while last_signal_id && after_signal_id < last_signal_id
              page = rows.where(signals[:id] > after_signal_id).where(signals[:id] <= last_signal_id).order(signals[:id]).limit(page_limit).all
              break if page.empty?

              eligible = page.find { |row| @review.valid_key?(row: row) }
              return eligible if eligible

              after_signal_id = page.last[:signal_id]
            end
            nil
          end

          def observation(signal:, vote:)
            # A rechecked GitHub delivery can be eligible for comparison
            # while its original signal remains neutral for confidence.
            observed = signal[:target_status] == 'task.completed' ? 'success' : 'failed'
            signal.slice(:signal_id, :task_id, :parent_id).merge(challenge_id: vote.id, outcome: observed)
          end

          def reasoning(task_id:, outcome:)
            "Predicted failure. Task #{task_id} reported #{outcome}."
          end

          def grade(outcome:)
            @output[:prediction] == outcome ? 'correct' : 'incorrect'
          end

          # Late children can end one streak and start another while their
          # parents predate the first question. Keep a delivery for the older
          # forecast if its parent or signal was already known to the next one.
          def eligibility(signal:)
            proposals = Sequel[:synapse_proposals]
            later = @review.workflow_proposals(synapse_id: @proposal[:synapse_id], tenant_id: @inputs[:tenant_id], repository: @inputs[:repository])
                           .where(proposals[:id] > @proposal[:id]).where(proposals[:signal_id] < signal[:signal_id]).order(proposals[:id]).first
            return :eligible unless later

            later = later.values
            inputs = json_load(later[:inputs]) if later[:inputs].is_a?(String)
            scope = %i[synapse_id relationship_id version tenant_id repository]
            return :unverified unless inputs.is_a?(Hash) && inputs.slice(*scope) == @inputs.slice(*scope)
            return :unverified unless inputs[:episode_signal_id] == later[:signal_id] && @review.issuing_review?(inputs: inputs)
            return :eligible if signal[:signal_id] <= inputs[:through_signal_id]
            return :superseded unless inputs.key?(:after_task_id)

            signal.values_at(:task_id, :parent_id).all? { |id| id > inputs[:after_task_id] } ? :superseded : :eligible
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_later_workflow_forecast, proposal_id: later[:id])
            :unverified
          end

          def observed_outcome(vote:)
            return unless @proposal[:status] == 'challenged'

            if @output.key?(:observation)
              saved = @output[:observation]
              return unless saved.is_a?(Hash) && saved[:signal_id].is_a?(Integer)

              signal = delivery(signal_id: saved[:signal_id])
              return unless signal && saved.eql?(observation(signal: signal, vote: vote))

              reported = saved[:outcome]
            else
              # Older votes named the task in a fixed sentence. Match the
              # whole sentence against a separately verified delivery.
              return if @inputs.key?(:after_task_id)

              signal = delivery
              return unless signal

              reported = signal[:downstream_outcome]
            end
            return unless vote.reasoning == reasoning(task_id: signal[:task_id], outcome: reported)

            observed = observation(signal: signal, vote: vote)[:outcome]
            observed if vote.outcome == grade(outcome: observed)
          end

          def record_grade(signal:, vote:)
            receipt = observation(signal: signal, vote: vote)
            output = @output.merge(observation: receipt)
            verdict = grade(outcome: receipt[:outcome])
            proposal_model = Legion::Extensions::Synapse::Data::Model::SynapseProposal
            options = proposal_model.db.database_type == :sqlite ? { mode: :immediate } : {}
            proposal_model.db.transaction(savepoint: true, **options) do
              identifiers = @proposal.slice(:id, :synapse_id, :signal_id, :proposal_type, :trigger, :inputs, :output, :status, :challenge_state)
              owned = proposal_model.where(identifiers)
              next false unless owned.for_update.first

              # A competing worker can withdraw a task while we wait for
              # this proposal. Check both sides again under the claim.
              next false unless @review.issuing_review?(inputs: @inputs) && delivery(signal_id: signal[:signal_id]) == signal

              now = proposal_model.instant(value: Time.now)
              case eligibility(signal: signal)
              when :unverified then next false
              when :superseded
                owned.update(status: 'expired', reviewed_at: now, next_review_at: nil)
                log.info("workflow_review action=expire proposal_id=#{@proposal[:id]} reason=later_forecast")
                next false
              end
              next false if owned.update(status: 'challenged', reviewed_at: now, next_review_at: nil, output: json_dump(output)).zero?

              target = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(id: vote.id, proposal_id: @proposal[:id], challenger_type: 'workflow',
                                                                                        verdict: 'support', outcome: nil, resolved_at: nil)
              reason = reasoning(task_id: signal[:task_id], outcome: receipt[:outcome])
              raise Sequel::Rollback unless target.update(reasoning: reason, outcome: verdict, resolved_at: now) == 1

              log.info("workflow_review action=grade proposal_id=#{@proposal[:id]} challenge_id=#{vote.id} task_id=#{signal[:task_id]} " \
                       "observed=#{receipt[:outcome]} outcome=#{verdict}")
              true
            end
          end
        end
      end
    end
  end
end
