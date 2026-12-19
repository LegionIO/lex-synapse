# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse'
require 'legion/extensions/synapse/actors/decay'

RSpec.describe Legion::Extensions::Synapse::Helpers::Confidence, 'native confidence policy' do
  let(:policy) { {} }
  let(:client) { Legion::Extensions::Synapse::Client.new }
  let(:synapse) { client.create(source_function_id: 4, target_function_id: 7) }

  around do |example|
    previous = Legion::Settings[:extensions]
    Legion::Settings.loader.settings[:extensions] = { synapse: { confidence: policy } }
    Legion::Extensions::Synapse::Data::Model::Synapse.db.transaction(rollback: :always) { example.run }
  ensure
    Legion::Settings.loader.settings[:extensions] = previous
  end

  it 'reads each starting score for new rows without rescoring existing records or unknown origins' do
    expect(synapse.confidence).to eq(0.7)
    policy[:starting_scores] = { explicit: 0.45, seeded: 0.2, emergent: 0, unknown: 1.0 }.freeze
    expect(described_class.starting_score('explicit')).to eq(0.45)
    expect(described_class.starting_score(:unknown)).to eq(0.5)
    expect(client.create(source_function_id: 5, target_function_id: 8, origin: 'seeded').confidence).to eq(0.2)
    expect(client.create(source_function_id: 6, target_function_id: 9, origin: 'emergent').confidence).to eq(0.0)
    expect(synapse.refresh.confidence).to eq(0.7)
  end

  it 'applies the configured fallback only to new rows with an unrecognized origin' do
    policy[:unknown_origin_score] = 0.15
    policy[:starting_scores] = { seeded: 0.35, external: 1.0 }
    expect(described_class.starting_score(:external, unknown_origin_score: 0.9)).to eq(0.15)
    expect(described_class.starting_score('seeded')).to eq(0.35)
    expect(described_class.reported_benefit(reports: [])[:estimate]).to eq(0.5)
    created = client.create(source_function_id: 10, target_function_id: 11, origin: 'external')
    expect(created.refresh.confidence).to eq(0.15)
    policy[:unknown_origin_score] = 0
    expect(described_class.starting_score('unrecognized')).to eq(0.0)
    expect(created.refresh.confidence).to eq(0.15)
  end

  it 'rejects invalid unknown-origin scores without discarding a valid origin override' do
    policy[:starting_scores] = { explicit: 0.8 }
    [nil, false, '0.25', -0.01, 1.1, Float::NAN, Float::INFINITY, Complex(0.1, 1)].each do |invalid|
      policy[:unknown_origin_score] = invalid
      expect(described_class.starting_score(:external)).to eq(0.5)
      expect(described_class.starting_score(:explicit)).to eq(0.8)
    end
  end

  it 'applies partial settings without changing another section, caller input or defaults' do
    policy[:starting_scores] = { explicit: 0.6 }.freeze
    policy[:adjustments] = { success: 0, other: 0.99 }.freeze
    policy.freeze
    settings = Legion::Extensions::Synapse::Settings.section(name: :confidence)
    expect(settings[:starting_scores]).to eq(explicit: 0.6, seeded: 0.5, emergent: 0.3)
    expect(settings[:adjustments]).to eq(success: 0, failure: -0.05, validation_failure: -0.03, consecutive_bonus: 0.05)
    settings[:starting_scores][:seeded] = 1.0
    expect(described_class.starting_score(:seeded)).to eq(0.5)
    expect(described_class.adjust(0.4, :other)).to eq(0.4)
    expect(Legion::Extensions::Synapse.default_settings[:confidence][:starting_scores][:explicit]).to eq(0.7)
    expect(Legion::Extensions::Synapse::Settings.section(name: :challenge)[:challenger_starting_confidence]).to eq(0.5)
    expect(policy[:starting_scores]).to eq(explicit: 0.6)
  end

  it 'uses one validated adjustment policy in memory and in atomic SQL, preserving the reported base delta' do
    policy[:adjustments] = { success: 0.03, failure: -0.1, validation_failure: -0.04, consecutive_bonus: 0.09 }
    policy[:consecutive_bonus_threshold] = 2
    allow(Legion::Events).to receive(:emit)
    synapse.update(confidence: 0.4, consecutive_successes: 1)
    at_limit = described_class.adjust_persisted(synapse: synapse, event: :success)
    expect(at_limit).to be_within(1e-10).of(described_class.adjust(0.4, :success, consecutive_successes: 2))
    expect(at_limit).to be_within(1e-10).of(0.43)

    # An intervening evaluation must win over the stale model instance.
    synapse.class.where(id: synapse.id).update(confidence: 0.5, consecutive_successes: 2)
    above_limit = described_class.adjust_persisted(synapse: synapse, event: :success, consecutive_bonus_threshold: 100)
    expect(above_limit).to be_within(1e-10).of(0.62)
    expect(synapse.consecutive_successes).to eq(3)
    expect(Legion::Events).to have_received(:emit).with('synapse.confidence_update', delta: 0.03, event: :success, new_confidence: above_limit)
    expect(above_limit).to be_within(1e-10).of(described_class.adjust(0.5, :success, consecutive_successes: 3))

    penalty = described_class.adjust_persisted(synapse: synapse, event: :validation_failure)
    expect(penalty).to be_within(1e-10).of(0.58)
    expect(penalty).to be_within(1e-10).of(described_class.adjust(above_limit, :validation_failure))
    expect(synapse.consecutive_successes).to eq(0)
    expect(client.handle_pain(synapse_id: synapse.id)[:confidence]).to be_within(1e-10).of(0.48)
    expect(synapse.refresh.confidence).to be_within(1e-10).of(described_class.adjust(penalty, :failure))
  end

  it 'clamps maximum rewards and penalties and allows a zero bonus threshold' do
    policy[:adjustments] = { success: 0, consecutive_bonus: 1, failure: -1 }
    policy[:consecutive_bonus_threshold] = 0
    expect(described_class.adjust(0.6, :success, consecutive_successes: 1)).to eq(1.0)
    expect(described_class.adjust_persisted(synapse: synapse, event: :success)).to eq(1.0)
    expect(described_class.adjust_persisted(synapse: synapse, event: :failure)).to eq(0.0)
    expect(described_class.adjust_persisted(synapse: synapse, event: :failure)).to eq(0.0)
  end

  it 'uses the same hourly factor during scheduled decay and standalone simulation' do
    start = Time.local(2026, 11, 18, 12)
    synapse.update(created_at: start, confidence: 0.8)
    actor = Legion::Extensions::Synapse::Actor::Decay.allocate
    policy[:decay_rate] = 0.5
    actor.action(now: start + 7200)
    expect(synapse.refresh.confidence).to eq(0.2)
    expect(synapse.confidence).to eq(described_class.decay(0.8, hours: 2))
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
      expect([described_class.autonomy_mode(value), described_class.can_filter?(value),
              described_class.can_transform?(value), described_class.can_self_modify?(value)]).to eq(expected)
    end
    synapse.update(confidence: 0.35)
    expect(client.evaluate(synapse_id: synapse.id)).to include(mode: :observe, passed: true, transformed: false)
    expect(synapse.refresh.confidence).to eq(0.35)
    expect(client.gaia_summary[:elevated_pain_count]).to eq(0)
    policy[:elevated_pain_threshold] = 0.36
    expect(client.gaia_summary).to include(elevated_pain_count: 1, health_score: 0.0)
    expect(client.gaia_reflection[:summary][:elevated_pain_count]).to eq(1)
    expect(described_class.autonomy_mode(0.35)).to eq(:observe)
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
    expect(synapse.signals_dataset.first.passed_attention).to be(false)
    expect(synapse.proposals_dataset.count).to eq(0)
    expect(described_class.autonomy_mode(synapse.refresh.confidence)).to eq(:autonomous)
  end

  it 'does not bypass attention or a disabled proposal policy at a lower autonomy threshold' do
    Legion::Settings[:extensions][:synapse][:proposals] = { enabled: false }
    policy[:autonomy_thresholds] = { filter: 0.1, transform: 0.2, autonomous: 0.3 }
    synapse.update(attention: '{"field":"value"}', transform: '{"template":"untrusted"}')
    conditioner = double('conditioner', evaluate: { valid: false, explanation: {} })
    transformer = double('transformer')
    expect(transformer).not_to receive(:transform)
    guarded = Legion::Extensions::Synapse::Client.new(conditioner_client: conditioner, transformer_client: transformer)
    expect(guarded.evaluate(synapse_id: synapse.id)).to include(mode: :autonomous, passed: false, transformed: false)
    expect(synapse.refresh.confidence).to eq(0.7)
    expect(synapse.proposals_dataset.count).to eq(0)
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
    expect(synapse.proposals_dataset.select_map(:status)).to eq(['pending'])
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

  it 'rejects invalid scalar, nested and nonfinite settings independently' do
    defaults = Legion::Extensions::Synapse.default_settings[:confidence]
    policy.merge!(starting_scores: { explicit: false, emergent: -1, seeded: Float::NAN },
                  adjustments: { success: -0.3, failure: 0.2, validation_failure: -2, consecutive_bonus: Float::INFINITY },
                  decay_rate: '0.75', consecutive_bonus_threshold: -1, elevated_pain_threshold: 1.1,
                  report_prior_weight: 0, related_topic_weight: Complex(0.5, 1))
    expect(Legion::Extensions::Synapse::Settings.section(name: :confidence)).to eq(defaults)
    policy.merge!(starting_scores: nil, adjustments: [], consecutive_bonus_threshold: 3.5, report_prior_weight: Float::MAX)
    expect(Legion::Extensions::Synapse::Settings.section(name: :confidence)).to eq(defaults)
    policy[:adjustments] = { success: 0.04, failure: 0.9 }
    expect(Legion::Extensions::Synapse::Settings.section(name: :confidence)[:adjustments]).to include(success: 0.04, failure: -0.05)
  end

  it 'retains the entire default threshold order on invalid or overlapping partial settings' do
    defaults = Legion::Extensions::Synapse.default_settings[:confidence][:autonomy_thresholds]
    [[], { filter: 0 }, { transform: 0.9 }, { autonomous: 0.6 }, { autonomous: 1.1 }, { filter: 0.2, transform: Float::NAN }].each do |bad|
      policy[:autonomy_thresholds] = bad
      expect(Legion::Extensions::Synapse::Settings.section(name: :confidence)[:autonomy_thresholds]).to eq(defaults)
    end
    policy[:autonomy_thresholds] = { transform: 0.5 }
    expect(described_class.can_transform?(0.5)).to be(true)
    expect(described_class.can_self_modify?(Float::INFINITY)).to be(false)
  end
end
