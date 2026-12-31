# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/helpers/relationship_wrapper'
require 'legion/extensions/synapse/actors/blast_radius'
require 'legion/extensions/synapse/actors/challenge'
require 'legion/extensions/synapse/actors/crystallize'
require 'legion/extensions/synapse/actors/decay'
require 'legion/extensions/synapse/actors/homeostasis'

RSpec.describe Legion::Extensions::Synapse, 'routing settings' do
  let(:client) { Legion::Extensions::Synapse::Client.new }
  let(:synapse) { client.create(source_function_id: 4, target_function_id: 7) }
  let(:proposal) do
    Legion::Extensions::Synapse::Data::Model::SynapseProposal.create(
      synapse_id: synapse.id, proposal_type: 'transform_mutation', trigger: 'proactive', status: 'pending', output: '{}'
    )
  end

  around do |example|
    Legion::Extensions::Synapse::Data::Model::Synapse.db.transaction(rollback: :always) { example.run }
  end

  it 'reads the individual actor periods without changing the hourly decay unit' do
    overrides = {
      confidence: { decay_interval_seconds: 45 }, homeostasis: { interval_seconds: 50 },
      blast_radius: { interval_seconds: 55 }, challenge: { interval_seconds: 60.5 }, crystallize: { interval_seconds: 65 }
    }
    Legion::Settings.with_overlay(extensions: { synapse: overrides }) do
      decay = Legion::Extensions::Synapse::Actor::Decay.allocate
      expect(decay.time).to eq(45)
      expect(Legion::Extensions::Synapse::Actor::Homeostasis.allocate.time).to eq(50)
      expect(Legion::Extensions::Synapse::Actor::BlastRadius.allocate.time).to eq(55)
      expect(Legion::Extensions::Synapse::Actor::Challenge.allocate.time).to eq(60.5)
      expect(Legion::Extensions::Synapse::Actor::Crystallize.allocate.time).to eq(65)
      synapse.update(created_at: Time.now - 120)
      expect(decay.action).to eq(decayed: 0)
    end
  end

  it 'rejects a nonpositive actor period instead of using a hardcoded replacement' do
    Legion::Settings.with_overlay(extensions: { synapse: { challenge: { interval_seconds: 0 } } }) do
      expect { Legion::Extensions::Synapse::Actor::Challenge.allocate.time }.to raise_error(ArgumentError, /interval_seconds/)
    end
  end

  it 'uses the same default strategy for new, wrapped, seeded and emergent routes and preserves explicit choices' do
    overrides = { routing_strategy: 'weighted', crystallize: { emergence_threshold: 2 } }
    Legion::Settings.with_overlay(extensions: { synapse: overrides }) do
      expect(synapse.routing_strategy).to eq('weighted')
      wrapped = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.wrap(relationship: { id: 99, trigger_function_id: 1, function_id: 2 })
      expect(wrapped.routing_strategy).to eq('weighted')
      expect(client.crystallize(signal_pairs: [{ source_function_id: 8, target_function_id: 9, count: 2 }])[:count]).to eq(1)
      entry = { content_type: 'synapse_pattern', confidence: 0.8, content: { source_function_id: 10, target_function_id: 11 } }
      expect(client.retrieve_and_seed(knowledge_entries: [entry])[:count]).to eq(1)
      expect(Legion::Extensions::Synapse::Data::Model::Synapse.where(origin: %w[emergent seeded]).select_map(:routing_strategy)).to eq(%w[weighted weighted])
      expect(client.create(source_function_id: 13, target_function_id: 14, routing_strategy: 'direct').routing_strategy).to eq('direct')
    end
    expect(client.create(source_function_id: 15, target_function_id: 16).routing_strategy).to eq('direct')
  end

  it 'applies a custom failure streak before automatically reverting a mutation' do
    client.mutate(synapse_id: synapse.id, mutation_type: 'route_changed', changes: { routing_strategy: 'weighted' }, trigger: 'manual')
    Legion::Settings.with_overlay(extensions: { synapse: { pain: { consecutive_failure_threshold: 2 } } }) do
      expect(client.handle_pain(synapse_id: synapse.id)).not_to have_key(:action)
      expect(client.handle_pain(synapse_id: synapse.id)).to include(action: :auto_revert, reverted: true, consecutive_failures: 2)
      expect(synapse.refresh.routing_strategy).to eq('direct')
    end
  end

  it 'converts the baseline to the configured window and ignores old failures' do
    synapse.update(baseline_throughput: 2.0)
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, downstream_outcome: 'failed', created_at: Time.now - 90)
    pain = { consecutive_failure_threshold: 0, dampening_window_seconds: 30, minimum_baseline_signals: 0, dampening_multiplier: 1.0 }
    Legion::Settings.with_overlay(extensions: { synapse: { pain: pain } }) do
      expect(client.handle_pain(synapse_id: synapse.id)).not_to have_key(:dampened)
      result = client.handle_pain(synapse_id: synapse.id)
      expect(result).to include(dampened: true, consecutive_failures: 0)
      expect(result).not_to have_key(:action)
    end
  end

  it 'allows immediate spikes at zero duration and uses the configured window, drought and smoothing values' do
    synapse.update(baseline_throughput: 1.0)
    quiet = client.create(source_function_id: 8, target_function_id: 9)
    quiet.update(baseline_throughput: 1.0)
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id)
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, created_at: Time.now - 45)
    homeostasis = { window_seconds: 30, spike_multiplier: 1.5, spike_duration_seconds: 0, drought_multiplier: 0.5, baseline_alpha: 1.0 }
    Legion::Settings.with_overlay(extensions: { synapse: { homeostasis: homeostasis } }) do
      expect(Legion::Extensions::Synapse::Actor::Homeostasis.allocate.action).to eq(spikes: 1, droughts: 1, updated: 2)
      expect(synapse.refresh.baseline_throughput).to eq(2.0)
      expect(quiet.refresh.baseline_throughput).to eq(0.0)
    end
    Legion::Settings.with_overlay(extensions: { synapse: { homeostasis: { baseline_alpha: 0 } } }) do
      expect(Legion::Extensions::Synapse::Helpers::Homeostasis.update_baseline(5.0, 100)).to eq(5.0)
    end
  end

  it 'keeps review mandatory for a high blast radius even when its multiplier is zero' do
    synapse.update(baseline_throughput: 2.0)
    blast = { thresholds: { high: { throughput: 1.0 } }, multipliers: { high: 0 } }
    Legion::Settings.with_overlay(extensions: { synapse: { blast_radius: blast } }) do
      expect(client.compute).to include(updated: 1)
      expect(synapse.refresh.blast_radius).to eq('HIGH')
      expect(client.blast_multiplier_for('HIGH')).to eq(0)
      expect(client.blast_multiplier_for('CRITICAL')).to eq(3.0)
      expect(client.challenge_proposal(proposal_id: proposal.id)).to include(deferred: true, reason: :reviewer_unavailable)
      expect(proposal.refresh.estimated_confidence_impact).to eq(0.0)
    end
  end

  it 'combines custom proposal weights, a throughput cap and a confidence scale' do
    synapse.update(blast_radius: 'MED', baseline_throughput: 0.25)
    3.times { Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id) }
    overrides = {
      challenge:    { impact_weights: { transform_mutation: 0.25 }, minimum_baseline_throughput: 2.0,
                   maximum_throughput_factor: 0.5, confidence_impact_scale: 0.25 },
      blast_radius: { multipliers: { med: 2.0 } }
    }
    Legion::Settings.with_overlay(extensions: { synapse: overrides }) do
      expect(client.challenge_proposal(proposal_id: proposal.id)[:success]).to be(true)
      expect(proposal.refresh.impact_score).to be_within(1e-8).of(0.175)
      expect(proposal.estimated_confidence_impact).to be_within(1e-8).of(0.125)
      expect(client.settings[:challenge][:impact_weights][:route_change]).to eq(0.8)
    end
  end

  it 'uses the zero-weight override and the configured outcome threshold independently' do
    2.times do |index|
      Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, transform_success: index.zero?)
    end
    challenge = { impact_weights: { transform_mutation: 0 }, outcome_observation_window: 2, outcome_success_threshold: 0.5 }
    Legion::Settings.with_overlay(extensions: { synapse: { challenge: challenge } }) do
      expect(client.challenge_proposal(proposal_id: proposal.id)[:decision]).to eq('auto_accepted')
      expect(proposal.refresh.impact_score).to eq(0)
      expect(client.apply_proposal(proposal_id: proposal.id)[:success]).to be(true)
      expect(client.resolve_challenge_outcomes(proposal_id: proposal.id)).to include(error: 'insufficient signals')
      2.times do |index|
        Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id, passed_attention: true,
                                                                       transform_success: index.zero?, created_at: Time.now)
      end
      expect(client.resolve_challenge_outcomes(proposal_id: proposal.id)).to include(success_rate: 0.5, resolved: 1)
      expect(client.challenges(proposal_id: proposal.id).first.outcome).to eq('correct')
    end
  end

  it 'limits reviewer history and retained reasoning while ignoring older observations' do
    synapse.update(blast_radius: 'HIGH')
    [0.2, 0.75].each do |confidence|
      Legion::Extensions::Synapse::Data::Model::SynapseChallenge.create(
        proposal_id: proposal.id, challenger_type: 'llm', verdict: 'support', outcome: 'correct', challenger_confidence: confidence
      )
    end
    reviewer = double('reviewer', transform: { success: true, result: { verdict: 'support', reasoning: 'observed' } })
    challenge = { challenger_history_limit: 1, reasoning_limit: 3 }
    Legion::Settings.with_overlay(extensions: { synapse: { challenge: challenge } }) do
      client.challenge_proposal(proposal_id: proposal.id, transformer_client: reviewer)
      review = client.challenges(proposal_id: proposal.id).find { |item| item.challenger_type == 'llm' }
      expect(review).to have_attributes(challenger_confidence: 0.75, reasoning: 'obs')
    end
  end

  it 'uses the configured replay trend and candidate eligibility on an existing client' do
    synapse.update(confidence: 0.6, created_at: Time.now - 7200)
    expect(client.promote(publish: false)[:candidate_count]).to eq(0)
    overrides = {
      knowledge:  { promotion_confidence_threshold: 0.55, stability_hours: 1, publish: false },
      confidence: { replay_trend_threshold: 0.75 }
    }
    Legion::Settings.with_overlay(extensions: { synapse: overrides }) do
      expect(client).not_to receive(:knowledge_provider)
      expect(client.promote).to include(candidate_count: 1, count: 0)
      expect(client.promote(synapse_id: synapse.id)).to include(candidate_count: 1, count: 0)
      expect(client.dream_replay(synapse_id: synapse.id)[:replays].first[:net_trend]).to eq(:declining)
    end
    expect(client.dream_replay(synapse_id: synapse.id)[:replays].first[:net_trend]).to eq(:improving)
  end

  it 'rejects malformed thresholds before claiming a review or sending knowledge to a provider' do
    overrides = {
      challenge: { impact_weights: { transform_mutation: -0.5 } },
      knowledge: { seed_confidence_threshold: -1, stability_hours: -1 }
    }
    Legion::Settings.with_overlay(extensions: { synapse: overrides }) do
      expect(client).not_to receive(:knowledge_provider)
      expect { client.promote }.to raise_error(ArgumentError, /knowledge/)
      expect { client.retrieve_and_seed }.to raise_error(ArgumentError, /seed_confidence_threshold/)
      expect { client.challenge_proposal(proposal_id: proposal.id) }.to raise_error(ArgumentError, /weight/)
      expect(proposal.refresh.challenge_state).to be_nil
      expect(proposal.status).to eq('pending')
    end
  end

  it 'applies one confidence threshold to the Apollo query and the returned candidates' do
    provider = double('Apollo')
    entries = [0.45, 0.55].each_with_index.map do |confidence, index|
      { confidence: confidence, content_type: 'synapse_pattern', content: { source_function_id: index + 1, target_function_id: 17 } }
    end
    expect(provider).to receive(:retrieve).once.with(hash_including(text: 'routes', limit: 2, min_confidence: 0.5, scope: :global))
                                          .and_return(success: true, entries: entries)
    knowledge = { query: 'routes', retrieval_limit: 2, seed_confidence_threshold: 0.5 }
    Legion::Settings.with_overlay(extensions: { synapse: { knowledge: knowledge } }) do
      expect(client.retrieve_and_seed(apollo_client: provider)[:count]).to eq(1)
      expect(Legion::Extensions::Synapse::Data::Model::Synapse.first.source_function_id).to eq(2)
    end
    Legion::Settings.with_overlay(extensions: { synapse: { knowledge: { retrieval_limit: 0 } } }) do
      expect(client.retrieve_and_seed(apollo_client: provider)[:count]).to eq(0)
    end
  end
end
