# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/runners/propose'

RSpec.describe Legion::Extensions::Synapse::Runners::Propose do
  subject(:proposer) { Legion::Extensions::Synapse::Client.new }

  let(:proposal_overrides) { {} }

  around do |example|
    Legion::Settings.with_overlay(extensions: { synapse: { proposals: proposal_overrides } }) { example.run }
  end

  let(:transformer_client) { double('TransformerClient') }
  let(:synapse) do
    Legion::Extensions::Synapse::Data::Model::Synapse.create(
      routing_strategy: 'direct', confidence: 0.85, baseline_throughput: 1.0,
      origin: 'explicit', status: 'active', version: 1
    )
  end
  let(:signal) do
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
      synapse_id: synapse.id, passed_attention: true, transform_success: true, latency_ms: 10
    )
  end

  before do
    allow(transformer_client).to receive(:transform).and_return(
      { success: true, result: { template: '{"mapped":"<%= input %>"}' } }
    )
  end

  after do
    Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).delete
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).delete
    synapse.delete
  end

  describe '#propose_reactive' do
    it 'asks once about a rejected rule without claiming a transformation failed or applying the answer' do
      synapse.update(transform: '{"template":"original"}')
      expect(transformer_client).to receive(:transform).with(hash_including(engine: :llm, transformation: include('declined'))).once
                                                       .and_return(success: true, result: { question: 'Did the source change?' })
      2.times do
        proposer.propose_reactive(synapse: synapse, payload: {}, signal_id: signal.id, attention_result: { passed: false },
                                  transform_result: { success: false }, transformer_client: transformer_client)
      end
      review = proposer.proposals(synapse_id: synapse.id).fetch(0)
      expect(review).to have_attributes(proposal_type: 'attention_mutation', challenge_state: 'review_only')
      expect(proposer.pending_challenges).to be_empty
      expect(proposer.review_proposal(proposal_id: review.id, status: 'approved')).to include(success: true)
      expect(proposer.apply_proposal(proposal_id: review.id)).to include(success: false, error: 'proposal requires a concrete change')
      expect(synapse.refresh.transform).to eq('{"template":"original"}')
    end

    context 'when synapse has no transform template' do
      it 'announces one template request before calling the injected transformer' do
        expect(proposer.log).to receive(:unknown).with(
          /\Aaction=gaia_llm_call source=lex-synapse operation=propose_llm_transform api=transform input_bytes=\d+ synapse_id=#{synapse.id}\z/
        ).once.ordered
        expect(transformer_client).to receive(:transform).with(hash_including(engine: :llm)).once.ordered.and_return(success: true, result: {})

        proposer.propose_reactive(
          synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true }, transformer_client: transformer_client
        )
      end

      it 'creates an llm_transform proposal' do
        expect do
          proposer.propose_reactive(
            synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
            attention_result: { passed: true }, transform_result: { success: true, result: { foo: 'bar' } },
            transformer_client: transformer_client
          )
        end.to change { Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count }.by(1)
      end

      it 'sets proposal_type to llm_transform' do
        proposer.propose_reactive(
          synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true, result: { foo: 'bar' } },
          transformer_client: transformer_client
        )
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).first
        expect(proposal.proposal_type).to eq('llm_transform')
      end

      it 'sets trigger to reactive' do
        proposer.propose_reactive(
          synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true, result: { foo: 'bar' } },
          transformer_client: transformer_client
        )
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).first
        expect(proposal.trigger).to eq('reactive')
      end

      it 'stores LLM output in the output field' do
        proposer.propose_reactive(
          synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true, result: { foo: 'bar' } },
          transformer_client: transformer_client
        )
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).first
        expect(proposal.output).not_to be_nil
      end

      it 'links to the triggering signal' do
        proposer.propose_reactive(
          synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true, result: { foo: 'bar' } },
          transformer_client: transformer_client
        )
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).first
        expect(proposal.signal_id).to eq(signal.id)
      end
    end

    context 'when transform failed' do
      before { synapse.update(transform: '{"template":"bad","engine":"erb"}') }

      it 'creates a transform_mutation proposal' do
        expect(proposer.log).to receive(:unknown).with(
          /\Aaction=gaia_llm_call source=lex-synapse operation=propose_transform_fix api=transform input_bytes=\d+ synapse_id=#{synapse.id}\z/
        ).once
        proposer.propose_reactive(
          synapse: synapse, payload: { foo: 'bar' }, signal_id: signal.id,
          attention_result: { passed: true },
          transform_result: { success: false, result: { foo: 'bar' }, error: ['schema mismatch'] },
          transformer_client: transformer_client
        )
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).first
        expect(proposal.proposal_type).to eq('transform_mutation')
      end
    end

    context 'when attention passed but downstream failed (pain correlation)' do
      before do
        synapse.update(attention: '{"all":[{"fact":"status","operator":"equal","value":"open"}]}')
        3.times do
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id: synapse.id, passed_attention: true, transform_success: true,
            downstream_outcome: 'failed', latency_ms: 5
          )
        end
      end

      it 'separates the failure trigger from the count shared with a reviewer' do
        synapse.update(transform: '{"template":"existing"}')
        expect(proposer.log).to receive(:unknown).with(
          /\Aaction=gaia_llm_call source=lex-synapse operation=propose_attention_adjustment api=transform input_bytes=\d+ synapse_id=#{synapse.id}\z/
        ).once
        propose = lambda do
          proposer.propose_reactive(
            synapse: synapse, payload: {}, signal_id: signal.id,
            attention_result: { passed: true }, transform_result: { success: true }, transformer_client: transformer_client
          )
        end
        proposal_overrides[:pain_correlation_threshold] = 4
        expect(propose.call[:proposals]).to be_empty
        proposal_overrides[:pain_correlation_threshold] = 0
        expect(propose.call[:proposals]).to be_empty
        proposal_overrides.merge!(pain_correlation_threshold: 2, failure_context_limit: 1)
        proposal = propose.call[:proposals].first
        expect(proposal).to be_a(Hash)
        expect(proposal).to include(proposal_type: 'attention_mutation', challenge_state: 'review_only')
        expect(Legion::JSON.load(proposal[:inputs])[:recent_failures]).to eq(1)
        expect(transformer_client).to have_received(:transform).once
      end

      it 'creates an attention_mutation proposal' do
        proposer.propose_reactive(
          synapse: synapse, payload: { status: 'open' }, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true, result: {} },
          transformer_client: transformer_client
        )
        proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
          synapse_id: synapse.id, proposal_type: 'attention_mutation'
        )
        expect(proposals.count).to be >= 1
      end
    end

    context 'when proposals are disabled' do
      before do
        proposal_overrides[:reactive] = false
      end

      it 'creates no proposals' do
        expect(proposer.log).not_to receive(:unknown)
        expect do
          proposer.propose_reactive(
            synapse: synapse, payload: {}, signal_id: signal.id,
            attention_result: { passed: true }, transform_result: { success: true, result: {} },
            transformer_client: transformer_client
          )
        end.not_to(change { Legion::Extensions::Synapse::Data::Model::SynapseProposal.count })
      end
    end

    context 'when transformer_client is nil' do
      it 'skips LLM proposals gracefully' do
        expect(proposer.log).not_to receive(:unknown)
        result = proposer.propose_reactive(
          synapse: synapse, payload: {}, signal_id: signal.id,
          attention_result: { passed: true }, transform_result: { success: true, result: {} },
          transformer_client: nil
        )
        expect(result[:proposals]).to eq([])
      end
    end
  end

  describe '#propose_proactive' do
    it 'does not grade a clean filter rejection as a failed transformation' do
      synapse.update(transform: '{"template":"original"}')
      12.times do
        Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, passed_attention: false, transform_success: false)
      end

      expect(proposer.propose_proactive[:proposals]).to be_empty
    end

    it 'asks for route review from completed downstream work and never installs the diagnostic as a strategy' do
      proposal_overrides.merge!(minimum_sample_size: 3, routing_sample_limit: 3)
      %w[success failed].each do |result|
        Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, passed_attention: true, transform_success: true,
                                                                       downstream_outcome: result)
      end
      pending = Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, passed_attention: true, transform_success: true)
      expect(proposer.propose_proactive[:proposals]).to be_empty
      pending.update(downstream_outcome: 'failed')
      review = proposer.propose_proactive[:proposals].first
      expect(review).to be_a(Hash)
      expect(review).to include(proposal_type: 'route_change', challenge_state: 'review_only')
      expect(Legion::JSON.load(review[:inputs])).to include(completed: 3, failed: 2)
      expect(proposer.propose_proactive[:proposals]).to be_empty
      expect(proposer.run_challenge_cycle).to include(applied: 0)
      expect(synapse.refresh.routing_strategy).to eq('direct')
    end

    context 'with degraded success rate' do
      before do
        synapse.update(confidence: 0.85)
        12.times do |i|
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id: synapse.id, passed_attention: true,
            transform_success: i < 6, latency_ms: 5
          )
        end
      end

      it 'creates a transform_mutation proposal' do
        proposer.propose_proactive
        proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
          synapse_id: synapse.id, trigger: 'proactive'
        )
        expect(proposals.count).to be >= 1
      end

      it 'evaluates only the latest signals within each configured sample' do
        proposal_overrides.merge!(minimum_sample_size: 3, success_sample_limit: 2, drift_sample_limit: 0, routing_sample_limit: 0)
        expect(proposer.propose_proactive[:proposals]).to be_empty
        proposal_overrides[:success_sample_limit] = 3
        proposal = proposer.propose_proactive[:proposals].first
        expect(Legion::JSON.load(proposal[:inputs])).to include(success_rate: 0.0, sample_size: 3)
      end

      it 'can analyze drift with success sampling disabled' do
        synapse.update(transform: '{"template":"x"}')
        proposal_overrides.merge!(minimum_sample_size: 2, success_sample_limit: 0, drift_sample_limit: 2, routing_sample_limit: 0)
        proposal = proposer.propose_proactive[:proposals].first
        expect(Legion::JSON.load(proposal[:inputs])).to include(drift_rate: 1.0, sample_size: 2)
      end

      it 'includes success rate in inputs' do
        proposer.propose_proactive
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
          synapse_id: synapse.id, trigger: 'proactive'
        ).first
        inputs = Legion::JSON.load(proposal.inputs)
        expect(inputs[:success_rate]).to be < 0.8
      end

      it 'keeps historical diagnostics separate from runnable templates' do
        synapse.update(transform: '{"template":"original"}')
        proposer.propose_proactive
        proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
          synapse_id: synapse.id, trigger: 'proactive'
        ).first

        expect(Legion::JSON.load(proposal.output)).to include(action: 'review_transform')
        expect(proposal.challenge_state).to eq('review_only')
        expect(proposer.run_challenge_cycle).to include(applied: 0)
        expect(synapse.refresh.transform).to eq('{"template":"original"}')
      end
    end

    context 'with healthy success rate' do
      before do
        synapse.update(confidence: 0.85)
        12.times do
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id: synapse.id, passed_attention: true, transform_success: true, latency_ms: 5
          )
        end
      end

      it 'creates no proposals' do
        expect do
          proposer.propose_proactive
        end.not_to(change { Legion::Extensions::Synapse::Data::Model::SynapseProposal.count })
      end
    end

    context 'with synapse below autonomous threshold' do
      before { synapse.update(confidence: 0.5) }

      it 'skips the synapse' do
        expect do
          proposer.propose_proactive
        end.not_to(change { Legion::Extensions::Synapse::Data::Model::SynapseProposal.count })
      end
    end

    context 'respects max_per_run' do
      before do
        proposal_overrides[:max_per_run] = 1
        synapse.update(confidence: 0.85, transform: '{"template":"x"}')
        12.times do |i|
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id: synapse.id, passed_attention: true,
            transform_success: i < 4, latency_ms: 5
          )
        end
      end

      it 'creates zero proposals with a zero limit' do
        proposal_overrides[:max_per_run] = 0
        expect(proposer.propose_proactive[:proposals]).to be_empty
        expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id)).to be_empty
      end

      it 'creates at most max_per_run proposals per synapse' do
        proposer.propose_proactive
        proposals = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
          synapse_id: synapse.id, trigger: 'proactive'
        )
        expect(proposals.count).to be <= 1
      end
    end

    context 'deduplicates pending proposals' do
      before do
        synapse.update(confidence: 0.85)
        12.times do |i|
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
            synapse_id: synapse.id, passed_attention: true,
            transform_success: i < 4, latency_ms: 5
          )
        end
      end

      it 'does not create duplicate proposals within window' do
        proposer.propose_proactive
        initial_count = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count
        proposer.propose_proactive
        expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count).to eq(initial_count)
      end
    end

    context 'when proactive is disabled' do
      before do
        proposal_overrides[:proactive] = false
      end

      it 'returns empty proposals' do
        result = proposer.propose_proactive
        expect(result[:proposals]).to eq([])
      end
    end
  end

  describe 'runtime exception reporting' do
    let(:request) { { transformer_client: transformer_client, prompt: 'prompt', operation: :propose_llm_transform, synapse_id: synapse.id } }

    it 'reports provider failures with operation context' do
      allow(transformer_client).to receive(:transform).and_raise(IOError, 'provider unavailable')
      expect(proposer.log).to receive(:unknown).with(/operation=propose_llm_transform api=transform input_bytes=6 /).once
      expect(proposer).to receive(:handle_exception).with(instance_of(IOError), level: :warn, operation: :proposal_llm)
      expect(proposer.send(:call_llm, **request)).to eq(output: nil)
    end

    it 'propagates programming errors' do
      allow(transformer_client).to receive(:transform).and_raise(NoMethodError, 'invalid call')
      expect { proposer.send(:call_llm, **request) }.to raise_error(NoMethodError)
    end
  end

  it 'keeps an empty target schema when using a standalone database without a host catalog' do
    synapse.update(target_function_id: 45)
    expect(proposer.send(:lookup_target_schema, synapse)).to eq({})
  end

  describe '#lookup_target_schema' do
    before do
      DB.create_table(:extensions) do
        primary_key :id
        String :name
      end
      DB.create_table(:runners) do
        primary_key :id
        Integer :extension_id
        String :name
      end
      DB.create_table(:functions) do
        primary_key :id
        Integer :runner_id
        String :name
        String :args
      end
      require 'legion/data/models/extension'
      require 'legion/data/models/runner'
      require 'legion/data/models/function'
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function])
      extension = Legion::Data::Model::Extension.create(name: 'lex-example')
      runner = Legion::Data::Model::Runner.create(extension_id: extension.id, name: 'target')
      target = Legion::Data::Model::Function.create(runner_id: runner.id, name: 'consume', args: '[ ["keyreq", "value"], ["key", "label"] ]')
      synapse.update(target_function_id: target.id)
    end

    after do
      Legion::Settings::Extensions.unregister_tool('legion-example-target-consume')
      DB.drop_table(:functions, :runners, :extensions)
    end

    it 'uses the actual numeric function ID to resolve the registered input schema' do
      schema = { type: 'object', properties: { value: { type: 'integer' } }, required: ['value'] }
      Legion::Settings::Extensions.register_tool('legion-example-target-consume',
                                                 extension: 'lex-example', runner: 'target', input_schema: schema)
      expect(proposer.send(:lookup_target_schema, synapse)).to eq(schema)
      proposer.propose_reactive(synapse: synapse, payload: {}, signal_id: signal.id,
                                attention_result: { passed: true }, transform_result: { success: true },
                                transformer_client: transformer_client)
      inputs = Legion::JSON.load(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).first.inputs)
      expect(inputs[:target_schema]).to eq(schema)
    end

    it 'uses persisted keyword signatures when no rich schema is registered' do
      expect(proposer.send(:lookup_target_schema, synapse)).to eq(
        type: 'object', properties: { value: {}, label: {} }, required: ['value']
      )
    end

    it 'uses the name-to-kind signature emitted by the Lex registry' do
      args = Legion::JSON.dump({ value: 'keyreq', label: 'key', extras: 'keyrest' })
      Legion::Data::Model::Function[synapse.target_function_id].update(args: args)
      expect(proposer.send(:lookup_target_schema, synapse)).to eq(
        type: 'object', properties: { value: {}, label: {} }, required: ['value']
      )
    end

    it 'returns an empty schema for an unknown persisted target' do
      synapse.update(target_function_id: 999_999)
      expect(proposer.send(:lookup_target_schema, synapse)).to eq({})
    end
  end
end
