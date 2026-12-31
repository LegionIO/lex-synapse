# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/helpers/challenge'

RSpec.describe Legion::Extensions::Synapse::Helpers::Challenge do
  describe 'constants' do
    it 'defines VALID_VERDICTS' do
      expect(described_class::VALID_VERDICTS).to contain_exactly('support', 'challenge', 'abstain')
    end

    it 'defines VALID_CHALLENGER_TYPES' do
      expect(described_class::VALID_CHALLENGER_TYPES).to contain_exactly('conflict', 'llm', 'workflow', 'issue_reference')
    end

    it 'defines VALID_OUTCOMES' do
      expect(described_class::VALID_OUTCOMES).to contain_exactly('correct', 'incorrect')
    end

    it 'registers a default impact weight for every proposal type' do
      expect(described_class.settings[:challenge][:impact_weights]).to eq(
        llm_transform: 0.7, route_change: 0.8, attention_mutation: 0.6, transform_mutation: 0.5, unknown: 0.5
      )
    end

    it 'defines extension defaults with expected keys' do
      expect(Legion::Extensions::Synapse.default_settings[:challenge]).to include(
        enabled: true, impact_threshold: 0.3,
        auto_accept_threshold: 0.85, auto_reject_threshold: 0.15
      )
    end
  end

  describe '.settings' do
    it 'returns the registered defaults without an override' do
      expect(described_class.settings[:challenge][:impact_threshold]).to eq(0.3)
      expect(described_class.settings[:challenge][:enabled]).to be true
    end

    it 'uses configured values and leaves other fields at their defaults' do
      Legion::Settings.with_overlay(extensions: { synapse: { challenge: { impact_threshold: 0.5, enabled: false } } }) do
        expect(described_class.settings[:challenge]).to include(impact_threshold: 0.5, enabled: false, auto_accept_threshold: 0.85)
        expect(described_class.above_impact_threshold?(impact_score: 0.4)).to be(false)
      end
    end
  end

  describe '.above_impact_threshold?' do
    it('returns true when above') { expect(described_class.above_impact_threshold?(impact_score: 0.5)).to be true }
    it('returns false when below') { expect(described_class.above_impact_threshold?(impact_score: 0.1)).to be false }
    it('returns true at boundary') { expect(described_class.above_impact_threshold?(impact_score: 0.3)).to be true }
  end
end
