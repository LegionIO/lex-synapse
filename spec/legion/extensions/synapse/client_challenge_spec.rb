# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'

RSpec.describe 'Synapse::Client challenge methods' do
  let(:client) { Legion::Extensions::Synapse::Client.new }

  after(:each) do
    Legion::Extensions::Synapse::Data::Model::SynapseChallenge.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseProposal.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseMutation.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::Synapse.each(&:delete)
  end

  let(:synapse) do
    Legion::Extensions::Synapse::Data::Model::Synapse.create(
      routing_strategy: 'direct', confidence: 0.85, status: 'active',
      origin: 'explicit', version: 1
    )
  end

  let(:proposal) do
    Legion::Extensions::Synapse::Data::Model::SynapseProposal.create(
      synapse_id: synapse.id, proposal_type: 'transform_mutation',
      trigger: 'proactive', status: 'pending', rationale: 'test'
    )
  end

  describe '#challenge_proposal' do
    it 'challenges a pending proposal' do
      result = client.challenge_proposal(proposal_id: proposal.id)
      expect(result[:success]).to be true
    end
  end

  describe '#run_challenge_cycle' do
    before do
      synapse.update(blast_radius: 'HIGH')
      proposal.update(output: '{"template":"reviewed"}')
    end

    it 'defers required review through the standalone client without a reviewer' do
      expect(client.run_challenge_cycle).to include(deferred: 1, applied: 0)
    end

    it 'uses the injected reviewer through the complete standalone client cycle' do
      reviewer = double('reviewer', transform: { success: true, result: 'VERDICT: SUPPORT' })
      reviewed_client = Legion::Extensions::Synapse::Client.new(transformer_client: reviewer)
      expect(reviewed_client.run_challenge_cycle).to include(deferred: 0, applied: 1)
      expect(synapse.refresh.transform).to eq(proposal.output)
    end
  end

  describe '#challenges' do
    it 'returns challenge records for a proposal' do
      client.challenge_proposal(proposal_id: proposal.id)
      results = client.challenges(proposal_id: proposal.id)
      expect(results).not_to be_empty
      expect(results.first.challenger_type).to eq('conflict')
    end
  end

  describe '#challenger_stats' do
    it 'returns stats hash' do
      stats = client.challenger_stats
      expect(stats).to include(:total, :correct, :by_type)
    end
  end
end
