# frozen_string_literal: true

require 'legion/extensions/synapse/helpers/issue_evidence'
require 'legion/extensions/synapse/helpers/workflow_review'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        # Forecasts concern the usefulness of a reference, never a person's
        # preferences, a routing reward or authorization to apply a change.
        class IssueReviews
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def initialize(workflow: Legion::Extensions::Synapse::Helpers::WorkflowReview.new, **)
            @workflow = workflow
            @policy = settings[:workflow_review]
          end

          def read(tenant_id:, limit:, since:, **)
            raise ArgumentError, 'tenant_id must be a string or nil' unless valid_scope?(tenant_id: tenant_id)

            # Data's tenant is optional. A nil tenant means unscoped jobs only.
            return { success: false, reason: :invalid_scope, reviews: [] } unless tenant_id == Legion::Settings.dig(:data, :tenant_id)

            rows = @workflow.issue_deliveries
            return { success: false, reason: :unavailable, reviews: [] } unless rows

            limit ||= @policy[:max_checks]
            since ||= Time.now - @policy[:window_seconds]
            raise ArgumentError, 'issue review limit must be a positive integer' unless limit.is_a?(Integer) && limit.positive?
            raise ArgumentError, 'issue review cutoff must be a Time' unless since.is_a?(Time)

            load_records(rows: rows.where(Sequel[:tasks][:tenant_id] => tenant_id))
            reviews = @proposals.reverse_each.filter_map do |proposal|
              next if (proposal.reviewed_at || proposal.created_at) < since

              present(proposal: proposal)
            end
            log.debug { "issue_reviews proposals=#{@proposals.size} confirmed=#{reviews.count { |item| item[:eligible_reference] }}" }
            { success: true, reviews: newest(reviews: reviews).first(limit) }
          end

          def cycle(issue_limit:, grade_limit:, **)
            result = { challenged: 0, resolved: 0 }
            rows = @workflow.issue_deliveries
            return result unless rows

            tenant = Legion::Settings.dig(:data, :tenant_id)
            return result unless valid_scope?(tenant_id: tenant)

            load_records(rows: rows.where(Sequel[:tasks][:tenant_id] => tenant))
            @proposals.each do |proposal|
              break if result[:resolved] >= grade_limit
              next unless proposal.status == 'pending'

              outcome = resolve(proposal: proposal)
              # All observations in this cycle belong to the same enrolled route.
              return result if outcome == :route_unavailable

              result[:resolved] += 1 if outcome
            end
            return result unless issue_limit.positive?

            candidates.each do |source|
              break if result[:challenged] >= issue_limit
              next if @claimed.include?(source[:signal_id])

              outcome = issue(source: source)
              break if outcome == :route_unavailable

              result[:challenged] += 1 if outcome
            end
            result
          end

          private

          def valid_scope?(tenant_id:)
            tenant_id.nil? || (tenant_id.is_a?(String) && !tenant_id.strip.empty?)
          end

          # A backfill arrives newest-first. Admission uses actual arrival
          # order. Readers need the most recent source changes first.
          def newest(reviews:)
            reviews.sort_by do |item|
              source = @observations.fetch(item[:source_signal_id])
              [item[:merged_at] || source[:occurred_at], item[:challenge_outcome] ? 1 : 0, item[:challenge_id]]
            end.reverse
          end

          # A fixed poll order must not give every slot to the same few
          # repositories. Existing proposals carry this order across restarts.
          def candidates
            last = @proposals.to_h { |proposal| [scope(row: @observations.fetch(proposal.signal_id)), proposal.id] }
            available = @groups.values.flat_map do |group|
              group.candidates(claimed: @claimed) { |row| row[:origin_status] == 'screened' }
            end
            available.sort_by { |row| [last.fetch(scope(row: row), 0), row[:signal_id]] }
          end

          def load_records(rows:)
            signals = Sequel[:synapse_signals]
            size = @policy[:issue_scan_limit]
            raise ArgumentError, 'workflow_review.issue_scan_limit must be a positive integer' unless size.is_a?(Integer) && size.positive?

            entries = rows.reverse_order(signals[:id]).limit(size).all.filter_map do |row|
              Legion::Extensions::Synapse::Helpers::TechnicalCanary.issue_observation(row: row)
            end
            @observations = entries.to_h { |row| [row[:signal_id], row] }
            @proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
              proposal_type: 'issue_reference', signal_id: @observations.keys
            ).order(:id).limit(size).all
            @claimed = @proposals.to_set(&:signal_id)
            @groups = entries.group_by { |row| scope(row: row) }.transform_values do |group|
              Legion::Extensions::Synapse::Helpers::IssueEvidence.new(observations: group, issued: @claimed)
            end
            @votes = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(
              proposal_id: @proposals.map(&:id), challenger_type: 'issue_reference'
            ).all.group_by(&:proposal_id)
          end

          def scope(row:)
            row.values_at(:tenant_id, :repository, :synapse_id, :version)
          end

          def transaction(source:, &)
            model = Legion::Extensions::Synapse::Data::Model::Synapse
            options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
            model.db.transaction(savepoint: true, **options) do
              records = model.where(id: source[:synapse_id], relationship_id: source[:relationship_id],
                                    version: source[:version], status: 'active')
              # PostgreSQL signal inserts hold a foreign-key reference to this route.
              # Keep competing reviewers exclusive without blocking those writers.
              route = if records.db.database_type == :postgres && records.supports_skip_locked?
                        records.for_no_key_update.skip_locked.first
                      else
                        records.for_update.first
                      end
              unless route
                log.debug { "issue_review action=defer reason=route_unavailable synapse_id=#{source[:synapse_id]}" }
                next :route_unavailable
              end
              next false unless current?(source: source)

              yield route
            end
          end

          def current?(source:)
            row = @workflow.issue_deliveries&.where(Sequel[:synapse_signals][:id] => source[:signal_id])&.first
            row && Legion::Extensions::Synapse::Helpers::TechnicalCanary.issue_observation(row: row) == source
          end

          def awaiting_measurement?(proposals:, source:)
            return false unless source[:kind] == 'merged_pull_request'

            anchors = @observations.values.filter_map do |row|
              row[:signal_id] if row[:origin_status] == 'screened' && row[:kind] == source[:kind] && scope(row: row) == scope(row: source)
            end
            proposals.where(status: 'pending', signal_id: anchors).any?
          end

          def issue(source:)
            group = @groups.fetch(scope(row: source))
            inputs = group.prediction(source: source)
            return false unless inputs

            transaction(source: source) do |route|
              proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: route.id, proposal_type: 'issue_reference')
              next false if proposals.where(signal_id: source[:signal_id]).any?
              next false if awaiting_measurement?(proposals: proposals, source: source)

              # Work already queued or accepted at reservation time cannot
              # become evidence for a prediction about the next observation.
              now = Time.now
              inputs = inputs.merge(
                source_task_id: source[:task_id], source_event_id: source[:event_id], version: route.version,
                issued_at: now.to_i, through_signal_id: Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: route.id).max(:id),
                after_task_id: Legion::Data::Model::Task.where(function_id: route.source_function_id, tenant_id: source[:tenant_id]).max(:id)
              )
              rationale = if inputs[:basis] == 'observed_issue'
                            'Check the next merge linked to this open issue.'
                          else
                            'Test the last reference decision on the next unseen change.'
                          end
              proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.create(
                synapse_id: route.id, signal_id: source[:signal_id], proposal_type: 'issue_reference',
                trigger: 'proactive', status: 'pending', challenge_state: 'review_only', inputs: json_dump(inputs), created_at: now,
                output: json_dump({ action: 'verify_reference' }), rationale: rationale
              )
              vote = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.create(
                proposal_id: proposal.id, challenger_type: 'issue_reference', challenger_confidence: nil, verdict: 'support', created_at: now,
                reasoning: "Prediction: #{inputs[:prediction]}. Require a verified closing event and passing checks on that pull request."
              )
              log.info("issue_review action=issue proposal_id=#{proposal.id} challenge_id=#{vote.id} source_task_id=#{source[:task_id]}")
              true
            end
          end

          def resolve(proposal:)
            details = evidence(proposal: proposal)
            return false unless details && details[:group].final?(result: details[:result])

            source, result, inputs, vote = details.values_at(:source, :result, :inputs, :vote)
            return false unless source[:origin_status] == 'screened' && @observations.fetch(result[:signal_id])[:origin_status] == 'screened'

            observed = result[:status] == 'verified_closure' ? 'usable' : 'insufficient'
            grade = inputs[:prediction] == observed ? 'correct' : 'incorrect'
            transaction(source: source) do
              next false unless current?(source: @observations.fetch(result[:signal_id]))
              next false if claimed_by_later_forecast?(proposal: proposal, source: source, result: result)

              owned = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
                id: proposal.id, status: 'pending', challenge_state: 'review_only', inputs: proposal.inputs, output: proposal.output
              )
              now = Time.now
              next false if owned.update(status: 'challenged', reviewed_at: now, output: json_dump(result)).zero?

              target = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(id: vote.id, proposal_id: proposal.id, outcome: nil)
              raise Sequel::Rollback unless target.update(outcome: grade, resolved_at: now) == 1

              log.info("issue_review action=grade proposal_id=#{proposal.id} challenge_id=#{vote.id} task_id=#{result[:task_id]} " \
                       "status=#{result[:status]} grade=#{grade} backfill=#{result[:backfill]}")
              true
            end
          end

          # A stale source cannot block a fresh question. If its evidence
          # returns later it may still use the newer source as its answer,
          # but never a delivery beyond that question on the same route.
          def claimed_by_later_forecast?(proposal:, source:, result:)
            return false unless source[:kind] == 'merged_pull_request'

            anchors = @observations.values.filter_map do |row|
              next unless row[:kind] == source[:kind] && row[:signal_id] < result[:signal_id]

              row[:signal_id] if scope(row: row) == scope(row: source)
            end
            Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: proposal.synapse_id, proposal_type: 'issue_reference',
                                                                            signal_id: anchors).where(Sequel[:id] > proposal.id).any?
          end

          def evidence(proposal:)
            return unless proposal.challenge_state == 'review_only' && %w[pending challenged].include?(proposal.status)

            votes = @votes[proposal.id]
            return unless votes&.one? && votes.first.verdict == 'support'

            source = @observations.fetch(proposal.signal_id)
            group = @groups.fetch(scope(row: source))
            return unless proposal.inputs.is_a?(String)

            inputs = json_load(proposal.inputs)
            return unless matching?(source: source, group: group, proposal: proposal, inputs: inputs)

            result = measurement(group: group, source: source, inputs: inputs, proposal: proposal)
            return unless persisted?(proposal: proposal, vote: votes.first, inputs: inputs, result: result)

            { source: source, group: group, inputs: inputs, vote: votes.first, result: result }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_issue_review, proposal_id: proposal.id)
            nil
          end

          # Record the last intervening unscreened delivery when a later
          # eligible observation is used. Reconstruct the same decision after
          # cache expiry without rewriting a previously recorded grade.
          def measurement(group:, source:, inputs:, proposal:)
            if proposal.status == 'pending'
              skipped = nil
              result = group.next_result(source: source, inputs: inputs) do |row|
                skipped = row[:signal_id] unless row[:origin_status] == 'screened'
                row[:origin_status] == 'screened'
              end
              return result unless result && skipped && result[:signal_id] > skipped

              return result.merge(skipped_through_signal_id: skipped)
            end
            return unless proposal.output.is_a?(String)

            saved = json_load(proposal.output)
            return unless saved.is_a?(Hash) && saved[:signal_id].is_a?(Integer)

            if saved.key?(:skipped_through_signal_id)
              skipped = saved[:skipped_through_signal_id]
              return unless skipped.is_a?(Integer) && skipped > inputs[:through_signal_id]

              inputs = inputs.merge(through_signal_id: skipped)
            end
            result = group.next_result(source: source, inputs: inputs, recorded_signal_id: saved[:signal_id])
            skipped ? result&.merge(skipped_through_signal_id: skipped) : result
          end

          def matching?(source:, group:, proposal:, inputs:)
            return false unless inputs.is_a?(Hash) && proposal.synapse_id == source[:synapse_id]
            return false if proposal.status == 'pending' && group.superseded?(source: source)
            return false unless inputs[:issued_at] == proposal.created_at.to_i
            return false unless inputs.values_at(:source_task_id, :source_event_id, :version) == source.values_at(:task_id, :event_id, :version)
            return false unless inputs.values_at(:issued_at, :through_signal_id, :after_task_id).all?(Integer)
            return false if inputs[:through_signal_id] < proposal.signal_id || inputs[:after_task_id] < source[:parent_id]

            inputs.slice(:basis, :prediction) == group.prediction(source: source)
          end

          def persisted?(proposal:, vote:, inputs:, result:)
            return false unless proposal.output.is_a?(String)

            output = json_load(proposal.output)
            return vote.outcome.nil? && output == { action: 'verify_reference' } if proposal.status == 'pending'
            return false unless vote.resolved_at && result && output == result

            observed = result[:status] == 'verified_closure' ? 'usable' : 'insufficient'
            vote.outcome == (inputs[:prediction] == observed ? 'correct' : 'incorrect')
          end

          def present(proposal:)
            details = evidence(proposal: proposal)
            return unless details

            source, group, inputs, vote, result = details.values_at(:source, :group, :inputs, :vote, :result)
            identified = inputs[:basis] == 'observed_issue'
            summary = source.slice(:repository, :relationship_id, :synapse_id)
                            .merge(inputs.slice(:basis, :prediction, :issued_at, :source_task_id))
                            .merge(source_signal_id: source[:signal_id], source_parent_id: source[:parent_id], proposal_id: proposal.id,
                                   challenge_id: vote.id, status: identified ? 'open' : 'pending', eligible_reference: false,
                                   source_origin_status: source[:origin_status], origin_status: 'unverified')
            summary.merge!(issue_number: source[:number], issue_revision: source[:revision], issue_evidence_id: source[:event_id]) if identified
            return summary unless result

            summary[:target_origin_status] = @observations.fetch(result[:signal_id])[:origin_status]
            screened = summary[:source_origin_status] == 'screened' && summary[:target_origin_status] == 'screened'
            summary[:origin_status] = 'screened' if screened
            return summary.merge(status: 'pending') if vote.outcome.nil? && group.final?(result: result)

            status = group.current_status(result: result)
            summary.merge(result, status: status, challenge_outcome: vote.outcome,
                          eligible_reference: screened && !vote.outcome.nil? && status == 'verified_closure').compact
          end
        end
      end
    end
  end
end
