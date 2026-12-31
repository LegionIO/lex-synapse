# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/runners/pain'
require 'legion/extensions/synapse/runners/revert'

RSpec.describe Legion::Extensions::Synapse::Runners::Pain do
  subject(:handler) { Legion::Extensions::Synapse::Client.new }

  let(:synapse) do
    Legion::Extensions::Synapse::Data::Model::Synapse.create(
      routing_strategy:    'direct',
      confidence:          0.7,
      baseline_throughput: 1.0,
      origin:              'explicit',
      status:              'active',
      version:             1
    )
  end

  after do
    Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse.id).delete
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).delete
    synapse.delete
  end

  describe '#handle_pain' do
    it 'returns error for nonexistent synapse' do
      result = handler.handle_pain(synapse_id: 99_999)
      expect(result[:success]).to be false
      expect(result[:error]).to eq('synapse not found')
    end

    it 'records a failed signal' do
      expect do
        handler.handle_pain(synapse_id: synapse.id)
      end.to change { Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count }.by(1)

      signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first
      expect(signal.downstream_outcome).to eq('failed')
    end

    it 'rejects an uncorrelated task without adding a second failure signal' do
      expect(handler.handle_pain(synapse_id: synapse.id, task_id: 42)[:success]).to be(false)
      expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count).to eq(0)
    end

    it 'resolves task-only notifications to their evaluation and handles redelivery once' do
      signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, task_id: 42)
      expect(handler.handle_pain(synapse_id: synapse.id, task_id: 42)[:success]).to be(true)
      confidence = synapse.refresh.confidence
      expect(handler.handle_pain(synapse_id: synapse.id, task_id: 42)).to include(duplicate: true)
      expect(synapse.refresh.confidence).to eq(confidence)
      expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count).to eq(1)
      expect(signal.refresh.downstream_outcome).to eq('failed')
    end

    it 'accepts a signal-only notification when its task was already attached' do
      signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, task_id: 42)
      expect(handler.handle_pain(synapse_id: synapse.id, signal_id: signal.id)).to include(success: true, consecutive_failures: 1)
      expect(signal.refresh.downstream_outcome).to eq('failed')
      expect(handler.handle_pain(synapse_id: synapse.id, signal_id: signal.id)).to include(duplicate: true)
    end

    it 'rejects mismatched and unknown signal IDs without reporting them as duplicates' do
      signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, task_id: 42)
      expect(handler.handle_pain(synapse_id: synapse.id, signal_id: signal.id, task_id: 99)).to include(success: false)
      expect(handler.handle_pain(synapse_id: synapse.id, signal_id: 999_999)).to include(success: false)
      expect(signal.refresh.downstream_outcome).to be_nil
      expect(synapse.refresh.confidence).to eq(0.7)
    end

    it 'rolls back the outcome claim when the confidence write fails' do
      signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, task_id: 42)
      allow(Legion::Extensions::Synapse::Helpers::Confidence).to receive(:adjust_persisted).and_raise(Sequel::DatabaseError, 'write failed')
      expect { handler.handle_pain(synapse_id: synapse.id, task_id: 42) }.to raise_error(Sequel::DatabaseError)
      expect(signal.refresh.downstream_outcome).to be_nil
    end

    it 'adjusts confidence down on failure' do
      original = synapse.confidence
      handler.handle_pain(synapse_id: synapse.id)
      synapse.reload
      expect(synapse.confidence).to be < original
    end

    it 'returns the new confidence' do
      result = handler.handle_pain(synapse_id: synapse.id)
      synapse.reload
      expect(result[:confidence]).to eq(synapse.confidence)
    end

    it 'returns consecutive failure count' do
      result = handler.handle_pain(synapse_id: synapse.id)
      expect(result[:consecutive_failures]).to eq(1)
    end

    it 'ignores pending and neutral evaluations when counting downstream failures' do
      [nil, 'skipped'].each do |outcome|
        handler.handle_pain(synapse_id: synapse.id)
        Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
          synapse_id: synapse.id, passed_attention: true, transform_success: true, downstream_outcome: outcome
        )
      end

      result = handler.handle_pain(synapse_id: synapse.id)
      expect(result[:consecutive_failures]).to eq(3)
      expect(result[:action]).to eq(:auto_revert)
    end

    it 'ends a failure streak on a completed successful outcome' do
      handler.handle_pain(synapse_id: synapse.id)
      Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
        synapse_id: synapse.id, passed_attention: true, transform_success: true, downstream_outcome: 'success'
      )

      result = handler.handle_pain(synapse_id: synapse.id)
      expect(result[:consecutive_failures]).to eq(1)
      expect(result).not_to have_key(:action)
    end

    it 'returns current autonomy mode' do
      result = handler.handle_pain(synapse_id: synapse.id)
      expect(result[:mode]).to be_a(Symbol)
    end

    context 'with 3 consecutive failures' do
      before do
        # Bump synapse to version 2 and record a mutation so revert has a prior state to restore
        before_state = Legion::JSON.dump({ attention: nil, transform: nil, routing_strategy: 'direct',
                                          confidence: 0.8, status: 'active' })
        after_state  = Legion::JSON.dump({ attention: nil, transform: nil, routing_strategy: 'direct',
                                          confidence: 0.7, status: 'active' })
        synapse.update(version: 2)
        Legion::Extensions::Synapse::Data::Model::SynapseMutation.create(
          synapse_id:    synapse.id,
          version:       2,
          mutation_type: 'confidence_changed',
          before_state:  before_state,
          after_state:   after_state,
          trigger:       'test',
          outcome:       'applied'
        )
        3.times do
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id:         synapse.id,
            passed_attention:   true,
            transform_success:  true,
            downstream_outcome: 'failed'
          )
        end
      end

      it 'triggers auto_revert' do
        result = handler.handle_pain(synapse_id: synapse.id)
        expect(result[:action]).to eq(:auto_revert)
        expect(result[:reverted]).to be true
        expect(result[:confidence]).to eq(synapse.refresh.confidence)
        expect(result[:mode]).to eq(Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: synapse.confidence))
      end
    end

    context 'when failure rate is extreme' do
      before do
        # More than baseline_signals * 2 failures in last 5 minutes
        # baseline_throughput=1.0, baseline_signals=max(5,5)=5, threshold=10
        11.times do
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id:         synapse.id,
            passed_attention:   true,
            transform_success:  true,
            downstream_outcome: 'failed'
          )
        end
      end

      it 'dampens the synapse' do
        result = handler.handle_pain(synapse_id: synapse.id)
        expect(result[:dampened]).to be true
        synapse.reload
        expect(synapse.status).to eq('dampened')
      end
    end
  end
end
