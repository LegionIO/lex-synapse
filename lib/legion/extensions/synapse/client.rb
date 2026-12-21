# frozen_string_literal: true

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

module Legion
  module Extensions
    module Synapse
      class Client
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

        def create(source_function_id:, target_function_id:, attention: nil, transform: nil,
                   routing_strategy: settings[:routing_strategy], origin: 'explicit', relationship_id: nil, **)
          Legion::Data::Model::Synapse::Synapse.create(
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
        end

        def proposals(synapse_id:, status: nil, **)
          proposals = Legion::Data::Model::Synapse::SynapseProposal.where(synapse_id: synapse_id)
          proposals = proposals.where(status: status) if status
          proposals.order(Sequel.desc(:id)).all
        end

        def review_proposal(proposal_id:, status:, **)
          return { success: false, error: "invalid status: #{status}" } unless Legion::Extensions::Synapse::Helpers::Proposals::VALID_STATUSES.include?(status)

          proposal = Legion::Data::Model::Synapse::SynapseProposal[proposal_id]
          return { success: false, error: 'proposal not found' } unless proposal

          proposal.update(status: status, reviewed_at: Time.now)
          { success: true, proposal_id: proposal_id, status: status }
        end

        def challenge_proposal(proposal_id:, transformer_client: @transformer_client, **)
          super(proposal_id: proposal_id, transformer_client: transformer_client)
        end

        def run_challenge_cycle(transformer_client: @transformer_client, **)
          super(transformer_client: transformer_client)
        end

        def challenges(proposal_id:, **)
          Legion::Data::Model::Synapse::SynapseChallenge.where(proposal_id: proposal_id).order(Sequel.desc(:id)).all
        end

        def challenger_stats(**)
          resolved = Legion::Data::Model::Synapse::SynapseChallenge.exclude(outcome: nil)
          {
            total:   resolved.count,
            correct: resolved.where(outcome: 'correct').count,
            by_type: resolved.group_and_count(:challenger_type).to_h { |r| [r[:challenger_type], r[:count]] }
          }
        end
      end
    end
  end
end
