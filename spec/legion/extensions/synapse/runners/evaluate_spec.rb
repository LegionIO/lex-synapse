# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/runners/evaluate'
require 'legion/extensions/synapse/helpers/proposals'

RSpec.describe Legion::Extensions::Synapse::Runners::Evaluate do
  subject(:evaluator) { Legion::Extensions::Synapse::Client.new }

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

  let(:conditioner_client) { double('ConditionerClient') }
  let(:transformer_client) { double('TransformerClient') }

  before do
    allow(conditioner_client).to receive(:evaluate).and_return({ valid: true, explanation: {} })
    allow(transformer_client).to receive(:transform).and_return({ success: true, result: { key: 'value' } })
  end

  after do
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).delete
    synapse.delete
  end

  describe '#evaluate' do
    it 'reports evaluation and timing without claiming a downstream outcome' do
      expect(evaluator.log).to receive(:info).with(
        /evaluate synapse_id=#{synapse.id} signal_id=\d+ mode=transform passed=true transformed=false success=true duration_ms=\d+/
      )
      evaluation = evaluator.evaluate(synapse_id: synapse.id)
      signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal[evaluation.fetch(:signal_id)]
      expect(signal.downstream_outcome).to be_nil
    end

    it 'warns on a missing conditioner without creating a signal or changing the response' do
      synapse.update(attention: '{"field":"value"}')
      allow(evaluator.log).to receive(:debug)
      expect(evaluator.log).to receive(:warn).with(/evaluate unavailable mode=transform reason=conditioner unavailable/)
      expect(evaluator.log).not_to receive(:info)
      result = evaluator.evaluate(synapse_id: synapse.id)
      expect(result).to include(success: false, passed: false, error: 'conditioner unavailable')
      expect(result).not_to have_key(:signal_id)
    end

    context 'at capability thresholds' do
      { 0.3 => :filter, 0.6 => :transform, 0.8 => :autonomous }.each do |confidence, mode|
        it "reports #{mode} at #{confidence} while enforcing attention" do
          synapse.update(confidence: confidence, attention: '{"field":"value"}')
          allow(conditioner_client).to receive(:evaluate).and_return(valid: false, explanation: {})
          result = evaluator.evaluate(synapse_id: synapse.id, conditioner_client: conditioner_client)
          expect(result).to include(mode: mode, passed: false, transformed: false)
        end
      end

      [0.6, 0.8].each do |confidence|
        it "executes a configured transform at #{confidence}" do
          synapse.update(confidence: confidence, transform: '{"template":"hello"}')
          result = evaluator.evaluate(synapse_id: synapse.id, transformer_client: transformer_client)
          expect(result[:transformed]).to be true
        end
      end
    end

    context 'with no attention or transform rules' do
      it 'returns success' do
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { foo: 'bar' })
        expect(result[:success]).to be true
      end

      it 'passes attention' do
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { foo: 'bar' })
        expect(result[:passed]).to be true
      end

      it 'records a signal' do
        expect do
          evaluator.evaluate(synapse_id: synapse.id, payload: { foo: 'bar' })
        end.to change { Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count }.by(1)
      end

      it 'adjusts confidence upward on success' do
        original = synapse.confidence
        evaluator.evaluate(synapse_id: synapse.id, payload: { foo: 'bar' })
        synapse.reload
        expect(synapse.confidence).to be > original
      end

      it 'includes latency_ms in result' do
        result = evaluator.evaluate(synapse_id: synapse.id, payload: {})
        expect(result[:latency_ms]).to be_a(Numeric)
      end
    end

    context 'when required execution capability is unavailable' do
      it 'does not bypass configured attention or learn from a missing conditioner' do
        synapse.update(attention: '{"field":"value"}', confidence: 0.85)
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { a: 1 }, transformer_client: transformer_client)

        expect(result).to include(success: false, passed: false, transformed: false, result: { a: 1 })
        expect(result[:error]).not_to be_nil
        expect(synapse.refresh.confidence).to eq(0.85)
        expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count).to eq(0)
        expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count).to eq(0)
      end

      it 'does not credit or penalize a configured transform without a transformer' do
        synapse.update(transform: '{"template":"hello","engine":"llm"}', confidence: 0.85)
        expect(evaluator.log).not_to receive(:unknown)
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { a: 1 })

        expect(result).to include(success: false, passed: true, transformed: false, result: { a: 1 })
        expect(result[:error]).not_to be_nil
        expect(synapse.refresh.confidence).to eq(0.85)
        expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count).to eq(0)
        expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count).to eq(0)
      end

      it 'preserves observe pass-through without learning from unavailable attention' do
        synapse.update(attention: '{"field":"value"}', confidence: 0.1)
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { a: 1 })

        expect(result).to include(success: true, passed: true, transformed: false, mode: :observe, result: { a: 1 })
        expect(synapse.refresh.confidence).to eq(0.1)
        expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count).to eq(0)
      end

      it 'does not require a transformer when confidence does not permit transforming' do
        synapse.update(transform: '{"template":"hello","engine":"llm"}', confidence: 0.5)
        expect(evaluator.log).not_to receive(:unknown)
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { a: 1 })

        expect(result).to include(success: true, passed: true, transformed: false, result: { a: 1 })
        expect(synapse.refresh.confidence).to be > 0.5
      end
    end

    context 'with attention rules and conditioner client' do
      before { synapse.update(attention: '{"field":"value"}') }

      it 'passes when conditioner returns valid: true' do
        allow(conditioner_client).to receive(:evaluate).and_return({ valid: true, explanation: {} })
        result = evaluator.evaluate(synapse_id: synapse.id, payload: {}, conditioner_client: conditioner_client)
        expect(result[:passed]).to be true
      end

      it 'suppresses signal when conditioner returns valid: false in filter mode' do
        synapse.update(confidence: 0.5) # filter mode: 0.3..0.6
        allow(conditioner_client).to receive(:evaluate).and_return({ valid: false, explanation: {} })
        result = evaluator.evaluate(synapse_id: synapse.id, payload: {}, conditioner_client: conditioner_client)
        expect(result[:passed]).to be false
        expect(result[:success]).to be false
      end
    end

    context 'in OBSERVE mode' do
      before { synapse.update(confidence: 0.1, attention: '{"field":"value"}') } # observe mode: 0.0..0.3

      it 'always passes through even when conditioner returns false' do
        allow(conditioner_client).to receive(:evaluate).and_return({ valid: false, explanation: {} })
        result = evaluator.evaluate(synapse_id: synapse.id, payload: {}, conditioner_client: conditioner_client)
        expect(result[:passed]).to be true
        expect(result[:mode]).to eq(:observe)
      end
    end

    context 'with neutral routing evidence' do
      it 'records the would-be rejection in observe mode without rewarding pass-through' do
        synapse.update(confidence: 0.1, attention: '{"field":"value"}', consecutive_successes: 7)
        allow(conditioner_client).to receive(:evaluate).and_return(valid: false, explanation: {})
        20.times do
          result = evaluator.evaluate(synapse_id: synapse.id, conditioner_client: conditioner_client)
          expect(result).to include(success: true, passed: true, mode: :observe)
        end
        expect(synapse.reload.confidence).to eq(0.1)
        expect(synapse.consecutive_successes).to eq(7)
        expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).select_map(:passed_attention)).to all(be false)
      end

      it 'does not promote an observing synapse with no attention rule' do
        synapse.update(confidence: 0.1)
        20.times { evaluator.evaluate(synapse_id: synapse.id) }
        expect(synapse.reload.confidence).to eq(0.1)
        expect(synapse.consecutive_successes).to eq(0)
      end

      [0.3, 0.5, 0.7, 0.85].each do |confidence|
        it "does not penalize clean attention rejection at confidence #{confidence}" do
          synapse.update(confidence: confidence, attention: '{"field":"value"}', consecutive_successes: 7)
          allow(conditioner_client).to receive(:evaluate).and_return(valid: false, explanation: {})
          result = evaluator.evaluate(synapse_id: synapse.id, conditioner_client: conditioner_client)
          expect(result[:passed]).to be false
          expect(synapse.reload.confidence).to eq(confidence)
          expect(synapse.consecutive_successes).to eq(7)
          expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.passed_attention).to be false
        end
      end
    end

    context 'with transform and transformer client' do
      before do
        synapse.update(confidence: 0.7, transform: '{"template":"hello"}')
        allow(transformer_client).to receive(:transform).and_return({ success: true, result: { transformed: true } })
      end

      it 'returns transformed result' do
        expect(evaluator.log).not_to receive(:unknown)
        result = evaluator.evaluate(synapse_id: synapse.id, payload: { a: 1 }, transformer_client: transformer_client)
        expect(result[:result]).to eq({ transformed: true })
        expect(result[:transformed]).to be true
      end

      it 'announces an explicit LLM transform with byte and field counts before dispatch' do
        synapse.update(transform: '{"transformation":"café","engine":"llm"}')
        expect(evaluator.log).to receive(:unknown).with(
          "action=gaia_llm_call source=lex-synapse operation=run_transform api=transform input_bytes=5 synapse_id=#{synapse.id} payload_fields=1"
        ).once.ordered
        expect(transformer_client).to receive(:transform).with(hash_including(engine: :llm, transformation: 'café')).once.ordered
                                                         .and_return(success: true, result: {})

        evaluator.evaluate(synapse_id: synapse.id, payload: { details: 'private' }, transformer_client: transformer_client)
      end

      it 'keeps static templates out of the LLM log' do
        synapse.update(transform: '{"template":"hello","engine":"static"}')
        expect(evaluator.log).not_to receive(:unknown)
        evaluator.evaluate(synapse_id: synapse.id, transformer_client: transformer_client)
      end

      it 'returns success true' do
        result = evaluator.evaluate(synapse_id: synapse.id, payload: {}, transformer_client: transformer_client)
        expect(result[:success]).to be true
      end
    end

    context 'when transform validation fails' do
      before do
        synapse.update(confidence: 0.7, transform: '{"template":"bad"}')
        allow(transformer_client).to receive(:transform).and_return({ success: false, errors: ['schema mismatch'] })
      end

      it 'returns success false' do
        result = evaluator.evaluate(synapse_id: synapse.id, payload: {}, transformer_client: transformer_client)
        expect(result[:success]).to be false
      end

      it 'adjusts confidence downward' do
        original = synapse.confidence
        evaluator.evaluate(synapse_id: synapse.id, payload: {}, transformer_client: transformer_client)
        synapse.reload
        expect(synapse.confidence).to be < original
      end
    end

    context 'with nonexistent synapse' do
      it 'returns error' do
        result = evaluator.evaluate(synapse_id: 99_999)
        expect(result[:success]).to be false
        expect(result[:error]).to eq('synapse not found')
      end
    end

    context 'with inactive synapse' do
      before { synapse.update(status: 'dampened') }

      it 'returns error' do
        result = evaluator.evaluate(synapse_id: synapse.id)
        expect(result[:success]).to be false
        expect(result[:error]).to eq('synapse not active')
      end
    end

    context 'in AUTONOMOUS mode with proposal hook' do
      let(:proposal_synapse) do
        Legion::Extensions::Synapse::Data::Model::Synapse.create(
          routing_strategy: 'direct', confidence: 0.85, baseline_throughput: 1.0,
          origin: 'explicit', status: 'active', version: 1
        )
      end

      after do
        Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: proposal_synapse.id).delete
        Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: proposal_synapse.id).delete
        proposal_synapse.delete
      end

      it 'calls propose_reactive when synapse is autonomous' do
        allow(transformer_client).to receive(:transform).and_return({ success: true, result: { template: 'x' } })

        result = evaluator.evaluate(
          synapse_id: proposal_synapse.id, payload: { a: 1 },
          transformer_client: transformer_client
        )
        expect(result[:success]).to be true
        proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: proposal_synapse.id)
        expect(proposals.count).to be >= 1
      end

      it 'does not propose when confidence is below autonomous threshold' do
        proposal_synapse.update(confidence: 0.5)

        evaluator.evaluate(synapse_id: proposal_synapse.id, payload: { a: 1 })
        proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: proposal_synapse.id)
        expect(proposals.count).to eq(0)
      end

      it 'does not propose when proposals are disabled' do
        Legion::Settings.with_overlay(extensions: { synapse: { proposals: { reactive: false } } }) do
          evaluator.evaluate(
            synapse_id: proposal_synapse.id, payload: { a: 1 },
            transformer_client: transformer_client
          )
        end
        proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: proposal_synapse.id)
        expect(proposals.count).to eq(0)
      end
    end
  end
end
