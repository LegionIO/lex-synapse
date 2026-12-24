# frozen_string_literal: true

require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/helpers/workflow_review'
require 'legion/extensions/synapse/helpers/issue_reviews'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        # A prediction about the next independent delivery never changes a
        # route. Its evidence, reviewer and grade survive a process restart.
        class WorkflowChallenges
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def initialize(**)
            @review = Legion::Extensions::Synapse::Helpers::WorkflowReview.new
            @sample = settings[:workflow_review][:history_limit]
          end

          def run(limit:, **)
            result = { challenged: 0, resolved: 0 }
            return result unless @review.available? && @review.review_route_id

            return result unless settings[:challenge][:outcome_observation_window].positive?

            budget = settings[:challenge][:max_per_cycle]
            result[:resolved] = resolve(limit: budget)
            allowance = Legion::Extensions::Synapse::Helpers::Proposals.proactive? ? [limit, settings[:proposals][:max_per_run]].min : 0
            result[:challenged] = review_failures(limit: allowance) if allowance.positive?
            issue_reviews = Legion::Extensions::Synapse::Helpers::IssueReviews.new(workflow: @review)
            issues = issue_reviews.cycle(issue_limit: allowance - result[:challenged], grade_limit: budget - result[:resolved])
            result.merge(issues) { |_key, workflow, issue| workflow + issue }
          end

          private

          def review_failures(limit:)
            challenged = 0
            reports = @review.completed_reviews.limit(@sample).all.uniq { |row| row[:tenant_id] }
            reports.each do |report|
              @review.verified_report(row: report)[:checks].each do |finding|
                next if finding[:repository] && finding[:origin_status] != 'screened'

                challenged += 1 if propose(finding: finding, tenant_id: report[:tenant_id])
                return challenged if challenged >= limit
              end
            end
            challenged
          end

          def propose(finding:, tenant_id:)
            model = Legion::Data::Model::Synapse::Synapse
            options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
            model.db.transaction(savepoint: true, **options) do
              route = model.where(id: finding[:synapse_id], relationship_id: finding[:relationship_id], version: finding[:version],
                                  status: 'active').for_update.first
              next false unless route
              next false if @review.prior_review(entry: finding, tenant_id: tenant_id)

              key = { synapse_id: route.id, signal_id: finding[:episode_signal_id], proposal_type: 'workflow_review' }
              signal_id = Legion::Data::Model::Synapse::SynapseSignal.max(:id)
              inputs = finding.merge(tenant_id: tenant_id, through_signal_id: signal_id)
              next false unless valid_evidence?(inputs: inputs)

              proposal = Legion::Data::Model::Synapse::SynapseProposal.create(
                **key, trigger: 'proactive', status: 'pending', challenge_state: 'review_only',
                       inputs: json_dump(inputs), output: json_dump({ action: 'verify_next_delivery', prediction: 'failed' }),
                       rationale: "#{finding[:failures]} consecutive failures. Check the next completed delivery on this route."
              )
              Legion::Data::Model::Synapse::SynapseChallenge.create(
                proposal_id: proposal.id, challenger_type: 'workflow', challenger_confidence: nil, verdict: 'support',
                reasoning: 'The failure streak predicts another failure. A successful delivery disproves it.'
              )
              log.info("workflow_review action=propose proposal_id=#{proposal.id} synapse_id=#{route.id} failures=#{finding[:failures]}")
              true
            end
          end

          def resolve(limit:)
            pending = Legion::Data::Model::Synapse::SynapseChallenge.where(challenger_type: 'workflow', outcome: nil).select(:proposal_id)
            proposals = Legion::Data::Model::Synapse::SynapseProposal.where(
              id: pending, status: 'pending', challenge_state: 'review_only', proposal_type: 'workflow_review'
            ).order(Sequel.asc(:next_review_at, nulls: :first), :id).limit(limit + 1).all
            resolved = 0
            proposals.first(limit).each do |proposal|
              signal = next_delivery(proposal: proposal)
              if signal
                resolved += 1 if record_grade(proposal: proposal, signal: signal)
              elsif proposals.size > limit
                # Only rotate a page when older unanswered questions would
                # otherwise prevent newer deliveries from being reviewed.
                Legion::Data::Model::Synapse::SynapseProposal.where(id: proposal.id, status: 'pending', next_review_at: proposal.next_review_at)
                                                             .update(next_review_at: Time.now + settings[:challenge][:interval_seconds])
              end
            end
            resolved
          end

          def next_delivery(proposal:)
            inputs = json_load(proposal.inputs)
            signals = Sequel[:synapse_signals]
            return unless valid_evidence?(inputs: inputs)

            @review.observations(tenant_id: inputs.fetch(:tenant_id), repository: inputs[:repository])
                   .where(signals[:synapse_id] => proposal.synapse_id, Sequel[:synapses][:version] => inputs.fetch(:version),
                          Sequel[:tasks][:relationship_id] => inputs.fetch(:relationship_id),
                          signals[:target_runner_class] => inputs.fetch(:runner_class), signals[:target_function] => inputs.fetch(:function))
                   .where(signals[:id] > inputs.fetch(:through_signal_id)).order(signals[:id]).limit(@sample)
                   .exclude(signals[:task_id] => inputs.fetch(:task_ids)).all.find { |row| @review.valid_key?(row: row) }
          end

          def valid_evidence?(inputs:)
            task = Sequel[:tasks]
            report = @review.completed_reviews.where(task[:id] => inputs.fetch(:review_task_id), task[:tenant_id] => inputs.fetch(:tenant_id)).first
            return false unless report

            original = @review.verified_report(row: report, through_signal_id: inputs.fetch(:through_signal_id))
            original[:checks].any? do |finding|
              next false if finding[:repository] && finding[:origin_status] != 'screened'

              finding.except(:origin_status) == inputs.except(:tenant_id, :through_signal_id, :origin_status)
            end
          end

          def record_grade(proposal:, signal:)
            # A locally rechecked result can be eligible for this comparison
            # while its original signal remains neutral for confidence.
            correct = %w[task.failed task.exception].include?(signal[:target_status])
            verdict = correct ? 'correct' : 'incorrect'
            options = proposal.db.database_type == :sqlite ? { mode: :immediate } : {}
            proposal.db.transaction(savepoint: true, **options) do
              owned = Legion::Data::Model::Synapse::SynapseProposal.where(id: proposal.id, status: 'pending', challenge_state: 'review_only')
              now = Time.now
              next false if owned.update(status: 'challenged', reviewed_at: now, next_review_at: nil).zero?

              review = Legion::Data::Model::Synapse::SynapseChallenge.where(proposal_id: proposal.id, challenger_type: 'workflow', outcome: nil)
              reason = "Predicted failure. Task #{signal[:task_id]} reported #{signal[:downstream_outcome]}."
              raise Sequel::Rollback unless review.update(reasoning: reason, outcome: verdict, resolved_at: now) == 1

              log.info("workflow_review action=grade proposal_id=#{proposal.id} task_id=#{signal[:task_id]} outcome=#{verdict}")
              true
            end
          end
        end
      end
    end
  end
end
