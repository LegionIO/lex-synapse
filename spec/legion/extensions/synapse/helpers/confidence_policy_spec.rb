# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse'
require 'legion/extensions/synapse/actors/decay'

RSpec.describe Legion::Extensions::Synapse::Helpers::Confidence, 'native confidence policy' do
  let(:policy) { {} }
  let(:proposals) { {} }
  let(:client) { Legion::Extensions::Synapse::Client.new }
  let(:synapse) { client.create(source_function_id: 4, target_function_id: 7) }

  around do |example|
    Legion::Settings.with_overlay(extensions: { synapse: { confidence: policy, proposals: proposals } }) do
      Legion::Extensions::Synapse::Data::Model::Synapse.db.transaction(rollback: :always) { example.run }
    end
  end

  it 'reads each starting score for new rows without rescoring existing records or unknown origins' do
    expect(synapse.confidence).to eq(0.7)
    policy[:starting_scores] = { explicit: 0.45, seeded: 0.2, emergent: 0, unknown: 1.0 }.freeze
    expect(described_class.starting_score(origin: 'explicit')).to eq(0.45)
    expect(described_class.starting_score(origin: :unknown)).to eq(0.5)
    expect(client.create(source_function_id: 5, target_function_id: 8, origin: 'seeded').confidence).to eq(0.2)
    expect(client.create(source_function_id: 6, target_function_id: 9, origin: 'emergent').confidence).to eq(0.0)
    expect(synapse.refresh.confidence).to eq(0.7)
  end

  it 'applies the configured fallback only to new rows with an unrecognized origin' do
    policy[:unknown_origin_score] = 0.15
    policy[:starting_scores] = { seeded: 0.35, external: 1.0 }
    expect(described_class.starting_score(origin: :external, unknown_origin_score: 0.9)).to eq(0.15)
    expect(described_class.starting_score(origin: 'seeded')).to eq(0.35)
    expect(described_class.reported_benefit(reports: [])[:estimate]).to eq(0.5)
    created = client.create(source_function_id: 10, target_function_id: 11, origin: 'external')
    expect(created.refresh.confidence).to eq(0.15)
    policy[:unknown_origin_score] = 0
    expect(described_class.starting_score(origin: 'unrecognized')).to eq(0.0)
    expect(created.refresh.confidence).to eq(0.15)
  end

  it 'rejects invalid unknown-origin scores without discarding a valid origin override' do
    policy[:starting_scores] = { explicit: 0.8 }
    [nil, false, '0.25', -0.01, 1.1, Float::NAN, Float::INFINITY, Complex(0.1, 1)].each do |invalid|
      policy[:unknown_origin_score] = invalid
      expect { described_class.starting_score(origin: :external) }.to raise_error(ArgumentError, /unknown_origin_score/)
      expect(described_class.starting_score(origin: :explicit)).to eq(0.8)
    end
  end

  it 'applies partial settings without changing another section, caller input or defaults' do
    policy[:starting_scores] = { explicit: 0.6 }.freeze
    policy[:adjustments] = { success: 0, other: 0.99 }.freeze
    policy.freeze
    settings = described_class.settings[:confidence]
    expect(settings[:starting_scores]).to eq(explicit: 0.6, seeded: 0.5, emergent: 0.3)
    expect(settings[:adjustments]).to eq(success: 0, failure: -0.05, validation_failure: -0.03, consecutive_bonus: 0.05, other: 0.99)
    settings[:starting_scores][:seeded] = 1.0
    expect(described_class.starting_score(origin: :seeded)).to eq(0.5)
    expect(described_class.adjust(confidence: 0.4, event: :other)).to eq(0.4)
    expect(Legion::Extensions::Synapse.default_settings[:confidence][:starting_scores][:explicit]).to eq(0.7)
    expect(described_class.settings[:challenge][:challenger_starting_confidence]).to eq(0.5)
    expect(policy[:starting_scores]).to eq(explicit: 0.6)
  end

  it 'uses one validated adjustment policy in memory and in atomic SQL, preserving the reported base delta' do
    policy[:adjustments] = { success: 0.03, failure: -0.1, validation_failure: -0.04, consecutive_bonus: 0.09 }
    policy[:consecutive_bonus_threshold] = 2
    allow(Legion::Events).to receive(:emit)
    synapse.update(confidence: 0.4, consecutive_successes: 1)
    at_limit = described_class.adjust_persisted(synapse: synapse, event: :success)
    expect(at_limit).to be_within(1e-10).of(described_class.adjust(confidence: 0.4, event: :success, consecutive_successes: 2))
    expect(at_limit).to be_within(1e-10).of(0.43)

    # An intervening evaluation must win over the stale model instance.
    Legion::Extensions::Synapse::Data::Model::Synapse.where(id: synapse.id).update(confidence: 0.5, consecutive_successes: 2)
    above_limit = described_class.adjust_persisted(synapse: synapse, event: :success, consecutive_bonus_threshold: 100)
    expect(above_limit).to be_within(1e-10).of(0.62)
    expect(synapse.consecutive_successes).to eq(3)
    expect(Legion::Events).to have_received(:emit).with('synapse.confidence_update', delta: 0.03, event: :success, new_confidence: above_limit)
    expect(above_limit).to be_within(1e-10).of(described_class.adjust(confidence: 0.5, event: :success, consecutive_successes: 3))

    penalty = described_class.adjust_persisted(synapse: synapse, event: :validation_failure)
    expect(penalty).to be_within(1e-10).of(0.58)
    expect(penalty).to be_within(1e-10).of(described_class.adjust(confidence: above_limit, event: :validation_failure))
    expect(synapse.consecutive_successes).to eq(0)
    expect(client.handle_pain(synapse_id: synapse.id)[:confidence]).to be_within(1e-10).of(0.48)
    expect(synapse.refresh.confidence).to be_within(1e-10).of(described_class.adjust(confidence: penalty, event: :failure))
  end

  it 'clamps maximum rewards and penalties and allows a zero bonus threshold' do
    policy[:adjustments] = { success: 0, consecutive_bonus: 1, failure: -1 }
    policy[:consecutive_bonus_threshold] = 0
    expect(described_class.adjust(confidence: 0.6, event: :success, consecutive_successes: 1)).to eq(1.0)
    expect(described_class.adjust_persisted(synapse: synapse, event: :success)).to eq(1.0)
    expect(described_class.adjust_persisted(synapse: synapse, event: :failure)).to eq(0.0)
    expect(described_class.adjust_persisted(synapse: synapse, event: :failure)).to eq(0.0)
  end

  it 'keeps a real boundary at transform after two penalties without promoting a lower score' do
    adjusted = 2.times.reduce(0.7) { |score, _| described_class.adjust(confidence: score, event: :failure) }
    2.times { described_class.adjust_persisted(synapse: synapse, event: :failure) }
    expect(synapse.refresh.confidence).to eq(0.6)
    expect(adjusted).to eq(0.6)
    expect(described_class.autonomy_mode(confidence: adjusted)).to eq(:transform)
    expect(described_class.autonomy_mode(confidence: 0.6.prev_float)).to eq(:filter)
  end

  it 'uses the same hourly factor during scheduled decay and standalone simulation' do
    start = Time.local(2026, 11, 18, 12)
    synapse.update(created_at: start, confidence: 0.8)
    actor = Legion::Extensions::Synapse::Actor::Decay.allocate
    policy[:decay_rate] = 0.5
    actor.action(now: start + 7200)
    expect(synapse.refresh.confidence).to eq(0.2)
    expect(synapse.confidence).to eq(described_class.decay(confidence: 0.8, hours: 2))
    policy[:decay_rate] = 1
    actor.action(now: start + 10_800)
    expect(synapse.refresh.confidence).to eq(0.2)
    expect(synapse.last_decay_at).to eq(start + 10_800)
    policy[:decay_rate] = 0
    actor.action(now: start + 14_400)
    expect(synapse.refresh.confidence).to eq(0.0)
  end

  it 'uses ordered thresholds in every capability reader and evaluation, independently of pain reporting' do
    policy[:autonomy_thresholds] = { filter: 0.4, transform: 0.7, autonomous: 0.9 }
    {
      0.39 => [:observe, false, false, false],
      0.4  => [:filter, true, false, false],
      0.7  => [:transform, true, true, false],
      0.9  => [:autonomous, true, true, true]
    }.each do |value, expected|
      expect([described_class.autonomy_mode(confidence: value), described_class.can_filter?(confidence: value),
              described_class.can_transform?(confidence: value), described_class.can_self_modify?(confidence: value)]).to eq(expected)
    end
    synapse.update(confidence: 0.35)
    expect(client.evaluate(synapse_id: synapse.id)).to include(mode: :observe, passed: true, transformed: false)
    expect(synapse.refresh.confidence).to eq(0.35)
    expect(client.gaia_summary[:elevated_pain_count]).to eq(0)
    policy[:elevated_pain_threshold] = 0.36
    expect(client.gaia_summary).to include(elevated_pain_count: 1, health_score: 0.0)
    expect(client.gaia_reflection[:summary][:elevated_pain_count]).to eq(1)
    expect(described_class.autonomy_mode(confidence: 0.35)).to eq(:observe)
  end

  it 'keeps an observe pass-through inert if thresholds change during the attention check' do
    policy[:autonomy_thresholds] = { filter: 0.75, transform: 0.8, autonomous: 0.9 }
    synapse.update(attention: '{"field":"value"}', transform: '{"template":"original"}')
    conditioner = double('conditioner')
    allow(conditioner).to receive(:evaluate) do
      policy[:autonomy_thresholds] = { filter: 0.1, transform: 0.2, autonomous: 0.3 }
      { valid: false, explanation: {} }
    end
    transformer = double('transformer')
    expect(transformer).not_to receive(:transform)
    guarded = Legion::Extensions::Synapse::Client.new(conditioner_client: conditioner, transformer_client: transformer)
    expect(guarded.evaluate(synapse_id: synapse.id)).to include(mode: :observe, passed: true, transformed: false)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.passed_attention).to be(false)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count).to eq(0)
    expect(described_class.autonomy_mode(confidence: synapse.refresh.confidence)).to eq(:autonomous)
  end

  it 'does not acquire proposal privileges when the threshold drops during an otherwise successful evaluation' do
    policy[:autonomy_thresholds] = { autonomous: 0.9 }
    synapse.update(attention: '{"field":"value"}')
    conditioner = double('conditioner')
    allow(conditioner).to receive(:evaluate) do
      policy[:autonomy_thresholds] = { autonomous: 0.65 }
      { valid: true }
    end
    transformer = double('transformer')
    expect(transformer).not_to receive(:transform)
    guarded = Legion::Extensions::Synapse::Client.new(conditioner_client: conditioner, transformer_client: transformer)
    expect(guarded.evaluate(synapse_id: synapse.id)).to include(mode: :transform, passed: true)
    expect(synapse.refresh.confidence).to be_within(1e-10).of(0.72)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count).to eq(0)
  end

  it 'does not bypass attention or a disabled proposal policy at a lower autonomy threshold' do
    proposals[:enabled] = false
    policy[:autonomy_thresholds] = { filter: 0.1, transform: 0.2, autonomous: 0.3 }
    synapse.update(attention: '{"field":"value"}', transform: '{"template":"untrusted"}')
    conditioner = double('conditioner', evaluate: { valid: false, explanation: {} })
    transformer = double('transformer')
    expect(transformer).not_to receive(:transform)
    guarded = Legion::Extensions::Synapse::Client.new(conditioner_client: conditioner, transformer_client: transformer)
    expect(guarded.evaluate(synapse_id: synapse.id)).to include(mode: :autonomous, passed: false, transformed: false)
    expect(synapse.refresh.confidence).to eq(0.7)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).count).to eq(0)
  end

  it 'can propose a review without executing a rejected transform or changing the live rule' do
    policy[:autonomy_thresholds] = { filter: 0.1, transform: 0.2, autonomous: 0.3 }
    rule = '{"template":"original"}'
    synapse.update(attention: '{"field":"value"}', transform: rule)
    conditioner = double('conditioner', evaluate: { valid: false, explanation: {} })
    transformer = double('transformer')
    expect(transformer).to receive(:transform).once.with(hash_including(engine: :llm)).and_return(success: true, result: { template: 'review' })
    guarded = Legion::Extensions::Synapse::Client.new(conditioner_client: conditioner, transformer_client: transformer)
    expect(guarded.evaluate(synapse_id: synapse.id)).to include(mode: :autonomous, passed: false, transformed: false)
    expect(synapse.refresh.transform).to eq(rule)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(synapse_id: synapse.id).select_map(:status)).to eq(['pending'])
  end

  it 'uses symmetric prior strength without overriding direct vetoes or widening the receipt contract' do
    negative = { id: 'a' * 64, order: 0, matched: true, success: false }
    positive = { id: 'b' * 64, order: 127, matched: true, success: true }
    policy[:report_prior_weight] = 3
    expect(described_class.reported_benefit(reports: [])[:estimate]).to eq(0.5)
    expect(described_class.reported_benefit(reports: [negative, negative], report_prior_weight: 0))
      .to eq(estimate: 0.428571, reports: 1, same_topic: 1, helpful: 0, declined: true)
    expect(described_class.reported_benefit(reports: [positive])).to include(estimate: 0.571429, declined: false)
    policy[:max_report_history] = 1
    expect(described_class.reported_benefit(reports: [negative, positive.merge(matched: false)])).to include(declined: true)
    expect(described_class.reported_benefit(reports: [negative] * 129)).to include(estimate: 0.5, reports: 0)
  end

  it 'rejects invalid scores and malformed starting scores before persisting them' do
    policy[:starting_scores] = { explicit: false, emergent: -1, seeded: Float::NAN }
    %i[explicit emergent seeded].each do |origin|
      expect { described_class.starting_score(origin: origin) }.to raise_error(ArgumentError, /starting_scores/)
    end
    policy[:starting_scores] = nil
    expect { client.create(source_function_id: 4, target_function_id: 7) }.to raise_error(ArgumentError, /starting_scores/)
    expect(Legion::Extensions::Synapse::Data::Model::Synapse.count).to eq(0)
  end

  it 'rejects invalid adjustments before touching the score or success streak' do
    synapse
    [
      [:success, []],
      [:success, { success: -0.3 }],
      [:failure, { failure: 0.2 }],
      [:validation_failure, { validation_failure: -2 }],
      [:success, { consecutive_bonus: Float::INFINITY }],
      [:failure, { success: 0.04, failure: 0.9 }]
    ].each do |event, invalid|
      policy[:adjustments] = invalid
      expect { described_class.adjust(confidence: 0.4, event: event) }.to raise_error(ArgumentError, /adjustments/)
      expect { described_class.adjust_persisted(synapse: synapse, event: event) }.to raise_error(ArgumentError, /adjustments/)
      expect(synapse.refresh.confidence).to eq(0.7)
      expect(synapse.consecutive_successes).to eq(0)
    end
    expect(described_class.adjust(confidence: 0.4, event: :success)).to be_within(1e-10).of(0.44)
  end

  it 'rejects invalid timing, streak and pain settings without silently changing defaults' do
    policy[:decay_rate] = '0.75'
    policy[:elevated_pain_threshold] = 1.1
    expect { described_class.decay(confidence: 0.7) }.to raise_error(ArgumentError, /decay_rate/)
    expect { Legion::Extensions::Synapse::Actor::Decay.allocate.action }.to raise_error(ArgumentError, /decay_rate/)
    expect { client.gaia_summary }.to raise_error(ArgumentError, /elevated_pain_threshold/)
    [-1, 3.5].each do |value|
      policy[:consecutive_bonus_threshold] = value
      expect { described_class.adjust(confidence: 0.4, event: :success) }.to raise_error(ArgumentError, /consecutive_bonus_threshold/)
    end
  end

  it 'rejects invalid prior and related topic weights before scoring' do
    [0, Float::MAX, Float::NAN, -1, '1'].each do |invalid|
      policy[:report_prior_weight] = invalid
      expect { described_class.reported_benefit(reports: []) }.to raise_error(ArgumentError, /report_prior_weight/)
    end
    policy[:report_prior_weight] = 1
    policy[:related_topic_weight] = Complex(0.5, 1)
    expect { described_class.reported_benefit(reports: []) }.to raise_error(ArgumentError, /related_topic_weight/)
  end

  it 'rejects invalid or overlapping partial settings without granting permissions' do
    [[], { filter: 0 }, { transform: 0.9 }, { autonomous: 0.6 }, { autonomous: 1.1 }, { filter: 0.2, transform: Float::NAN }].each do |bad|
      policy[:autonomy_thresholds] = bad
      expect { described_class.can_self_modify?(confidence: 0.95) }.to raise_error(ArgumentError, /autonomy_thresholds/)
    end
    policy[:autonomy_thresholds] = { transform: 0.5 }
    expect(described_class.can_transform?(confidence: 0.5)).to be(true)
    expect(described_class.can_self_modify?(confidence: Float::INFINITY)).to be(false)
  end
end
