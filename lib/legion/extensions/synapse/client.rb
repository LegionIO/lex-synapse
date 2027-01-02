# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/runners/evaluate'
require 'legion/extensions/synapse/runners/pain'
require 'legion/extensions/synapse/runners/crystallize'
require 'legion/extensions/synapse/runners/mutate'
require 'legion/extensions/synapse/runners/revert'
require 'legion/extensions/synapse/runners/report'
require 'legion/extensions/synapse/runners/gaia_report'
require 'legion/extensions/synapse/runners/dream'
require 'legion/extensions/synapse/runners/promote'
require 'legion/extensions/synapse/runners/retrieve'
require 'legion/extensions/synapse/runners/propose'
require 'legion/extensions/synapse/runners/blast_radius'
require 'legion/extensions/synapse/runners/challenge'
require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/helpers/issue_reviews'

module Legion
  module Extensions
    module Synapse
      class Client
        include Legion::Logging::Helper
        include Legion::Extensions::Synapse::Runners::Evaluate
        include Legion::Extensions::Synapse::Runners::Pain
        include Legion::Extensions::Synapse::Runners::Crystallize
        include Legion::Extensions::Synapse::Runners::Mutate
        include Legion::Extensions::Synapse::Runners::Revert
        include Legion::Extensions::Synapse::Runners::Report
        include Legion::Extensions::Synapse::Runners::GaiaReport
        include Legion::Extensions::Synapse::Runners::Dream
        include Legion::Extensions::Synapse::Runners::Promote
        include Legion::Extensions::Synapse::Runners::Retrieve
        include Legion::Extensions::Synapse::Runners::Propose
        include Legion::Extensions::Synapse::Runners::BlastRadius
        include Legion::Extensions::Synapse::Runners::Challenge

        # Preserve the standalone scalar helpers without exposing them as jobs.
        def blast_multiplier_for(blast_radius_tier, **)
          Legion::Extensions::Synapse::Helpers::Challenge.blast_multiplier_for(blast_radius_tier: blast_radius_tier)
        end

        def requires_llm_review?(blast_radius_tier, **)
          Legion::Extensions::Synapse::Helpers::Challenge.requires_llm_review?(blast_radius_tier: blast_radius_tier)
        end

        attr_reader :conditioner_client, :transformer_client

        # Client is nested below the gem namespace, outside a runner boundary.
        def segments(**) = [:synapse]

        def initialize(conditioner_client: nil, transformer_client: nil, apollo_client: nil, **)
          @apollo_client = apollo_client
          @conditioner_client = conditioner_client
          @transformer_client = transformer_client
        end

        def promote(apollo_client: @apollo_client, **)
          super
        end

        def retrieve_and_seed(apollo_client: @apollo_client, **)
          super
        end

        def evaluate(synapse_id:, payload: {}, conditioner_client: @conditioner_client, transformer_client: @transformer_client, **)
          super
        end

        def relationship_status(relationship_id:, include_disabled: false, **)
          Legion::Extensions::Synapse::Helpers::RelationshipWrapper.status(relationship_id: relationship_id, include_disabled: include_disabled)
        end

        def enroll_relationship(relationship_id:, **)
          Legion::Extensions::Synapse::Helpers::RelationshipWrapper.enroll(relationship_id: relationship_id)
        end

        def issue_reviews(tenant_id: nil, since: nil, limit: nil, **)
          Legion::Extensions::Synapse::Helpers::IssueReviews.new.read(tenant_id: tenant_id, since: since, limit: limit)
        end

        def workflow_reviews(tenant_id: nil, limit: nil, since: nil, include_reviews: false, **)
          Legion::Extensions::Synapse::Helpers::WorkflowReview.new.history(
            tenant_id: tenant_id, limit: limit, since: since, include_reviews: include_reviews
          )
        end

        def create(source_function_id:, target_function_id:, attention: nil, transform: nil,
                   routing_strategy: settings[:routing_strategy], origin: 'explicit', relationship_id: nil, **)
          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
          log.debug { "create synapse source=#{source_function_id} target=#{target_function_id} origin=#{origin}" }
          synapse = Legion::Extensions::Synapse::Data::Model::Synapse.create(
            source_function_id: source_function_id,
            target_function_id: target_function_id,
            attention:          attention,
            transform:          transform,
            routing_strategy:   routing_strategy,
            origin:             origin,
            relationship_id:    relationship_id,
            confidence:         Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: origin),
            status:             origin == 'emergent' ? 'observing' : 'active'
          )
          elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
          log.info("create synapse_id=#{synapse.id} status=#{synapse.status} strategy=#{routing_strategy} duration_ms=#{elapsed}")
          synapse
        end

        def proposals(synapse_id:, status: nil, **)
          proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse_id)
          proposals = proposals.where(status: status) if status
          rows = proposals.order(Sequel.desc(:id)).all
          log.debug { "proposals synapse_id=#{synapse_id} status=#{status} count=#{rows.size}" }
          rows
        end

        def review_proposal(proposal_id:, status:, **)
          started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
          unless Legion::Extensions::Synapse::Helpers::Proposals::VALID_STATUSES.include?(status)
            log.warn("review_proposal rejected proposal_id=#{proposal_id} invalid status=#{status}")
            return { success: false, error: "invalid status: #{status}" }
          end

          proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal[proposal_id]
          unless proposal
            log.warn("review_proposal rejected proposal_id=#{proposal_id} reason=not_found")
            return { success: false, error: 'proposal not found' }
          end

          if proposal.challenge_state == 'review_only' && %w[auto_accepted applied].include?(status)
            return { success: false, error: 'proposal requires a concrete change' }
          end

          fields = { status: status, reviewed_at: Legion::Extensions::Synapse::Data::Model::SynapseProposal.instant(value: Time.now) }
          fields[:next_review_at] = nil
          fields[:challenge_state] = nil if proposal.challenge_state == 'challenging'
          changed = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal_id).exclude(status: 'applied').update(fields)
          return { success: false, error: 'proposal already applied' } if changed.zero?

          elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
          log.info("review_proposal proposal_id=#{proposal_id} status=#{status} duration_ms=#{elapsed}")
          { success: true, proposal_id: proposal_id, status: status }
        end

        def challenge_proposal(proposal_id:, transformer_client: @transformer_client, **)
          super(proposal_id: proposal_id, transformer_client: transformer_client)
        end

        def run_challenge_cycle(transformer_client: @transformer_client, **)
          super(transformer_client: transformer_client)
        end

        def blast_tier(synapse_id:, **)
          super(synapse_id: synapse_id)[:tier]
        end

        def pending_challenges(limit: nil, **)
          Legion::Extensions::Synapse::Helpers::Challenge.pending_reviews(limit: limit)
        end

        def challenges(proposal_id:, **)
          rows = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(proposal_id: proposal_id).order(Sequel.desc(:id)).all
          log.debug { "challenges proposal_id=#{proposal_id} count=#{rows.size}" }
          rows
        end

        def challenger_stats(**)
          resolved = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.exclude(outcome: nil)
          stats = {
            total:   resolved.count,
            correct: resolved.where(outcome: 'correct').count,
            by_type: resolved.group_and_count(:challenger_type).to_h { |r| [r[:challenger_type], r[:count]] }
          }
          log.debug { "challenger_stats total=#{stats[:total]} correct=#{stats[:correct]}" }
          stats
        end
      end
    end
  end
end
