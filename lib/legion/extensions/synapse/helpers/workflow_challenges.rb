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
            model = Legion::Extensions::Synapse::Data::Model::Synapse
            options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
            model.db.transaction(savepoint: true, **options) do
              route = model.where(id: finding[:synapse_id], relationship_id: finding[:relationship_id], version: finding[:version],
                                  status: 'active').for_update.first
              next false unless route
              next false if @review.prior_review(entry: finding, tenant_id: tenant_id)

              signal_id = Legion::Extensions::Synapse::Data::Model::SynapseSignal.max(:id)
              # A late signal or another child of an existing parent is not
              # independent work initiated after this forecast.
              task_id = Legion::Data::Model::Task.where(tenant_id: tenant_id).max(:id)
              inputs = finding.merge(tenant_id: tenant_id, through_signal_id: signal_id, after_task_id: task_id)
              next false unless @review.issuing_review?(inputs: inputs)

              proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.create(
                synapse_id: route.id, signal_id: finding[:episode_signal_id], proposal_type: 'workflow_review',
                trigger: 'proactive', status: 'pending', challenge_state: 'review_only',
                inputs: json_dump(inputs), output: json_dump(Legion::Extensions::Synapse::Helpers::WorkflowForecast.question),
                rationale: "#{finding[:failures]} consecutive failures. Check the next completed delivery on this route."
              )
              Legion::Extensions::Synapse::Data::Model::SynapseChallenge.create(
                proposal_id: proposal.id, challenger_type: 'workflow', challenger_confidence: nil, verdict: 'support',
                reasoning: 'The failure streak predicts another failure. A successful delivery disproves it.'
              )
              log.info("workflow_review action=propose proposal_id=#{proposal.id} synapse_id=#{route.id} failures=#{finding[:failures]}")
              true
            end
          end

          def resolve(limit:)
            pending = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(challenger_type: 'workflow', outcome: nil).select(:proposal_id)
            proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
              id: pending, status: 'pending', challenge_state: 'review_only', proposal_type: 'workflow_review'
            ).order(Sequel.asc(:next_review_at, nulls: :first), :id).limit(limit + 1).all
            resolved = 0
            proposals.first(limit).each do |proposal|
              forecast = Legion::Extensions::Synapse::Helpers::WorkflowForecast.new(review: @review, proposal: proposal.values)
              if forecast.resolve
                resolved += 1
              elsif proposals.size > limit
                # Only rotate a page when older unanswered questions would
                # otherwise prevent newer deliveries from being reviewed.
                Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal.id, status: 'pending', next_review_at: proposal.next_review_at)
                                                                         .update(next_review_at: Time.now + settings[:challenge][:interval_seconds])
              end
            end
            resolved
          end
        end
      end
    end
  end
end
