# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/helpers/proposals'

RSpec.describe Legion::Extensions::Synapse::Helpers::Proposals do
  describe 'constants' do
    it 'defines VALID_PROPOSAL_TYPES' do
      expect(described_class::VALID_PROPOSAL_TYPES).to include('llm_transform', 'attention_mutation',
                                                               'transform_mutation', 'route_change', 'workflow_review', 'issue_reference')
    end

    it 'defines VALID_TRIGGERS' do
      expect(described_class::VALID_TRIGGERS).to include('reactive', 'proactive')
    end

    it 'defines VALID_STATUSES' do
      expect(described_class::VALID_STATUSES).to include('pending', 'approved', 'rejected', 'applied', 'expired')
    end

    it 'defines extension defaults' do
      expect(Legion::Extensions::Synapse.default_settings[:proposals]).to include(
        enabled: true, reactive: true, proactive: true,
        proactive_interval: 300, max_per_run: 3
      )
    end
  end

  describe '.settings' do
    it 'uses the default settings for both kinds of proposals' do
      expect(described_class.settings[:proposals]).to include(enabled: true, max_per_run: 3, proactive_interval: 300)
      expect(described_class.settings[:proposals][:llm_engine_options]).to eq(temperature: 0.3, max_tokens: 1024)
      expect(described_class.reactive?).to be true
      expect(described_class.proactive?).to be true
    end

    it 'disables both proposal paths on a standalone client without losing other values' do
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { enabled: false, max_per_run: 5 } } }) do
        expect(described_class.settings[:proposals]).to include(enabled: false, max_per_run: 5, proactive_interval: 300)
        expect(described_class.reactive?).to be false
        expect(described_class.proactive?).to be false
        client = Legion::Extensions::Synapse::Client.new
        result = client.propose_reactive(
          synapse: nil, payload: {}, signal_id: nil, attention_result: {}, transform_result: {},
          transformer_client: Object.new
        )
        expect(result).to eq(proposals: [])
        expect(client.propose_proactive).to eq(proposals: [])
      end
    end

    it 'can disable proactive analysis independently' do
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { proactive: false } } }) do
        expect(described_class.proactive?).to be false
        expect(described_class.reactive?).to be true
      end
    end

    it 'can disable reactive learning independently' do
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { reactive: false } } }) do
        expect(described_class.reactive?).to be false
        expect(described_class.proactive?).to be true
      end
    end
  end
end
