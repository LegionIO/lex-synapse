# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/helpers/confidence'

RSpec.describe Legion::Extensions::Synapse::Helpers::Confidence do
  describe '.reported_benefit' do
    def report(index:, matched: true, success: true, **)
      { id: format('%064x', index), order: index, matched: matched, success: success }
    end

    it 'reports verified votes and duration while preserving the caller log context' do
      logger = described_class.log
      expect(logger).to receive(:debug) do |&diagnostic|
        expect(diagnostic.call).to match(/reported_benefit window_limit=\d+ related_weight=/)
      end
      expect(logger).to receive(:info) do |message|
        expect(message).to match(/reported_benefit reports=1 same_topic=1 helpful=1 declined=false estimate=0.666667 duration_ms=\d+/)
        expect(Legion::Logging::Helper.current_log_method).to eq('work_review')
      end
      previous = Legion::Logging::Helper.current_log_method
      result = described_class.with_log_context(:work_review) do
        described_class.reported_benefit(reports: [report(index: 1)])
      end
      expect(result).to include(reports: 1, helpful: 1)
      expect(Legion::Logging::Helper.current_log_method).to eq(previous)
    end

    it 'starts neutral without reports, regardless of technical completions' do
      neutral = { estimate: 0.5, reports: 0, same_topic: 0, helpful: 0, declined: false }
      expect(described_class.reported_benefit(reports: [], trace_id: 1)).to eq(neutral)
      expect(described_class.reported_benefit(reports: [report(index: 0).merge(kind: 'check')])).to eq(neutral)
    end

    it 'uses an independent vote only once and keeps inputs unchanged' do
      row = report(index: 1).freeze
      result = described_class.reported_benefit(reports: [row, row, row].freeze)
      expect(result).to include(estimate: 0.666667, reports: 1, helpful: 1, same_topic: 1, declined: false)
    end

    it 'keeps all related reports together below the weight of a single matching report' do
      related = Array.new(120) { |i| report(index: i, matched: false) }
      direct = report(index: 122, success: false)
      result = described_class.reported_benefit(reports: [direct, *related])
      expect(result).to include(declined: true, reports: 121, helpful: 120, same_topic: 1)
      expect(result[:estimate]).to be < 0.5
    end

    it 'uses the latest same-topic human decision for a veto' do
      earlier = report(index: 2, success: false)
      later = report(index: 5)
      unrelated = report(index: 9, matched: false, success: false)
      expect(described_class.reported_benefit(reports: [later, unrelated, earlier])[:declined]).to be(false)
      expect(described_class.reported_benefit(reports: [earlier, report(index: 8, matched: false)])[:declined]).to be(true)
    end

    context 'with native extension settings' do
      let(:policy) { {} }

      around do |example|
        Legion::Settings.with_overlay(extensions: { synapse: { confidence: policy } }) { example.run }
      end

      it 'scores the latest distinct reports while keeping their original history indices' do
        policy[:max_report_history] = 2
        first = report(index: 2, success: false)
        second = report(index: 100)
        third = report(index: 127)
        rows = [third, first, second, third.dup]
        expect(described_class.reported_benefit(reports: rows)).to eq(
          estimate: 0.75, reports: 2, same_topic: 2, helpful: 2, declined: false
        )
        expect(rows.map { |row| row[:order] }).to eq([127, 2, 100, 127])
      end

      it 'retains a direct rejection outside a narrow window until a direct approval supersedes it' do
        policy[:max_report_history] = 1
        negative = report(index: 1, success: false)
        related = report(index: 124, matched: false)
        recent = report(index: 127)
        expect(described_class.reported_benefit(reports: [related, negative])).to include(reports: 1, same_topic: 0, declined: true)
        expect(described_class.reported_benefit(reports: [related, negative, recent])).to include(reports: 1, same_topic: 1, declined: false)
      end

      it 'honors zero and fractional transfer weight independently of direct reports' do
        other = report(index: 10, matched: false)
        policy[:related_topic_weight] = 0
        expect(described_class.reported_benefit(reports: [other])[:estimate]).to eq(0.5)
        expect(described_class.reported_benefit(reports: [other, report(index: 111)])[:estimate]).to eq(0.666667)
        policy[:related_topic_weight] = 0.5
        expect(described_class.reported_benefit(reports: [other])[:estimate]).to eq(0.555556)
      end

      it 'rejects oversized, nonpositive and noninteger windows before scoring' do
        [129, -1, 0, 1.2].each do |invalid|
          policy[:max_report_history] = invalid
          expect { described_class.reported_benefit(reports: [report(index: 127)]) }.to raise_error(ArgumentError, /max_report_history/)
        end
      end

      it 'rejects invalid transfer weights while preserving the input safety bound' do
        [Float::INFINITY, -0.1, 1.01].each do |invalid|
          policy[:related_topic_weight] = invalid
          expect { described_class.reported_benefit(reports: [report(index: 1, matched: false)]) }
            .to raise_error(ArgumentError, /related_topic_weight/)
        end
        policy[:related_topic_weight] = 1
        expect(described_class.reported_benefit(reports: Array.new(129) { |i| report(index: i) })[:reports]).to eq(0)
      end

      it 'does not publish routing events or accept policy overrides from an invocation' do
        expect(Legion::Events).not_to receive(:emit)
        rows = [report(index: 0), report(index: 1, matched: false)]
        result = described_class.reported_benefit(reports: rows, max_report_history: 1, related_topic_weight: 0)
        expect(result).to include(estimate: 0.714286, reports: 2)
      end
    end

    it 'discards invalid input and rejects oversized histories' do
      invalid = [nil, {}, report(index: 0, success: 1), report(index: 1, matched: 'yes'), report(index: 128),
                 report(index: 2).merge(id: 'not-a-receipt'), report(index: 3).merge(text: 'private')]
      expect(described_class.reported_benefit(reports: invalid)[:reports]).to eq(0)
      expect(described_class.reported_benefit(reports: [report(index: 1)] * 129)[:reports]).to eq(0)
    end
  end

  describe 'VALID_STATUSES' do
    it 'includes active, observing, and dampened' do
      expect(described_class::VALID_STATUSES).to contain_exactly('active', 'observing', 'dampened')
    end
  end

  describe 'EVALUABLE_STATUSES' do
    it 'is a subset of VALID_STATUSES' do
      expect(described_class::EVALUABLE_STATUSES - described_class::VALID_STATUSES).to be_empty
    end

    it 'excludes dampened' do
      expect(described_class::EVALUABLE_STATUSES).not_to include('dampened')
    end
  end

  describe 'VALID_ORIGINS' do
    it 'matches the default starting score keys' do
      scores = Legion::Extensions::Synapse.default_settings[:confidence][:starting_scores]
      expect(Legion::Extensions::Synapse::Helpers::Confidence::VALID_ORIGINS.map(&:to_sym)).to contain_exactly(*scores.keys)
    end
  end

  describe 'VALID_OUTCOMES' do
    it 'includes success and failed' do
      expect(described_class::VALID_OUTCOMES).to contain_exactly('success', 'failed')
    end
  end

  describe '.starting_score' do
    it 'returns 0.7 for explicit origin' do
      expect(described_class.starting_score(origin: :explicit)).to eq(0.7)
    end

    it 'returns 0.3 for emergent origin' do
      expect(described_class.starting_score(origin: :emergent)).to eq(0.3)
    end

    it 'returns 0.5 for seeded origin' do
      expect(described_class.starting_score(origin: :seeded)).to eq(0.5)
    end

    it 'returns 0.5 for unknown origin' do
      expect(described_class.starting_score(origin: :unknown)).to eq(0.5)
    end

    it 'accepts string origin and converts to symbol' do
      expect(described_class.starting_score(origin: 'explicit')).to eq(0.7)
    end
  end

  describe '.adjust' do
    it 'increases confidence by 0.02 on success' do
      expect(described_class.adjust(confidence: 0.5, event: :success)).to be_within(0.0001).of(0.52)
    end

    it 'decreases confidence by 0.05 on failure' do
      expect(described_class.adjust(confidence: 0.5, event: :failure)).to be_within(0.0001).of(0.45)
    end

    it 'decreases confidence by 0.03 on validation_failure' do
      expect(described_class.adjust(confidence: 0.5, event: :validation_failure)).to be_within(0.0001).of(0.47)
    end

    it 'applies consecutive bonus of 0.05 when consecutive_successes > 50' do
      result = described_class.adjust(confidence: 0.5, event: :success, consecutive_successes: 51)
      expect(result).to be_within(0.0001).of(0.57)
    end

    it 'does not apply consecutive bonus when consecutive_successes == 50' do
      result = described_class.adjust(confidence: 0.5, event: :success, consecutive_successes: 50)
      expect(result).to be_within(0.0001).of(0.52)
    end

    it 'does not apply consecutive bonus for non-success events' do
      result = described_class.adjust(confidence: 0.5, event: :failure, consecutive_successes: 100)
      expect(result).to be_within(0.0001).of(0.45)
    end

    it 'clamps result at 0.0 when confidence would go negative' do
      expect(described_class.adjust(confidence: 0.02, event: :failure)).to eq(0.0)
    end

    it 'clamps result at 1.0 when confidence would exceed max' do
      expect(described_class.adjust(confidence: 0.99, event: :success)).to eq(1.0)
    end

    it 'keeps the current confidence for an unknown event' do
      expect(described_class.adjust(confidence: 0.5, event: :unknown_event)).to be_within(0.0001).of(0.5)
    end
  end

  describe '.decay' do
    it 'reduces confidence by the default hourly rate after 1 hour' do
      expect(described_class.decay(confidence: 1.0, hours: 1)).to be_within(0.0001).of(0.998)
    end

    it 'reduces confidence over multiple hours' do
      expect(described_class.decay(confidence: 1.0, hours: 10)).to be_within(0.0001).of(0.998**10)
    end

    it 'decays from a non-1.0 starting confidence' do
      expect(described_class.decay(confidence: 0.5, hours: 1)).to be_within(0.0001).of(0.5 * 0.998)
    end

    it 'defaults to 1 hour of decay' do
      expect(described_class.decay(confidence: 0.8)).to be_within(0.0001).of(0.8 * 0.998)
    end

    it 'clamps result at 0.0 for very low confidence over many hours' do
      expect(described_class.decay(confidence: 0.0, hours: 1000)).to eq(0.0)
    end
  end

  describe '.autonomy_mode' do
    it 'returns :observe for confidence 0.0' do
      expect(described_class.autonomy_mode(confidence: 0.0)).to eq(:observe)
    end

    it 'returns :observe for confidence 0.15 (within observe range)' do
      expect(described_class.autonomy_mode(confidence: 0.15)).to eq(:observe)
    end

    it 'returns :filter at the inclusive 0.3 threshold' do
      expect(described_class.autonomy_mode(confidence: 0.3)).to eq(:filter)
    end

    it 'returns :filter for confidence 0.31 (above observe range)' do
      expect(described_class.autonomy_mode(confidence: 0.31)).to eq(:filter)
    end

    it 'returns :filter for confidence 0.5 (within filter range)' do
      expect(described_class.autonomy_mode(confidence: 0.5)).to eq(:filter)
    end

    it 'returns :transform at the inclusive 0.6 threshold' do
      expect(described_class.autonomy_mode(confidence: 0.6)).to eq(:transform)
    end

    it 'returns :transform for confidence 0.61 (above filter range)' do
      expect(described_class.autonomy_mode(confidence: 0.61)).to eq(:transform)
    end

    it 'returns :transform for confidence 0.7 (within transform range)' do
      expect(described_class.autonomy_mode(confidence: 0.7)).to eq(:transform)
    end

    it 'returns :autonomous at the inclusive 0.8 threshold' do
      expect(described_class.autonomy_mode(confidence: 0.8)).to eq(:autonomous)
    end

    it 'returns :autonomous for confidence 0.81 (above transform range)' do
      expect(described_class.autonomy_mode(confidence: 0.81)).to eq(:autonomous)
    end

    it 'returns :autonomous for confidence 1.0 (max)' do
      expect(described_class.autonomy_mode(confidence: 1.0)).to eq(:autonomous)
    end
  end

  describe 'boundary consistency' do
    {
      0.2999 => [:observe, false, false, false],
      0.3    => [:filter, true, false, false],
      0.3001 => [:filter, true, false, false],
      0.5999 => [:filter, true, false, false],
      0.6    => [:transform, true, true, false],
      0.6001 => [:transform, true, true, false],
      0.7999 => [:transform, true, true, false],
      0.8    => [:autonomous, true, true, true],
      0.8001 => [:autonomous, true, true, true]
    }.each do |confidence, expected|
      it "agrees on the mode and capabilities at #{confidence}" do
        expect([
                 described_class.autonomy_mode(confidence: confidence), described_class.can_filter?(confidence: confidence),
                 described_class.can_transform?(confidence: confidence), described_class.can_self_modify?(confidence: confidence)
               ]).to eq(expected)
      end
    end
  end

  describe '.can_filter?' do
    it 'returns true when confidence is exactly 0.3' do
      expect(described_class.can_filter?(confidence: 0.3)).to be true
    end

    it 'returns true when confidence is above 0.3' do
      expect(described_class.can_filter?(confidence: 0.5)).to be true
    end

    it 'returns false when confidence is below 0.3' do
      expect(described_class.can_filter?(confidence: 0.29)).to be false
    end
  end

  describe '.can_transform?' do
    it 'returns true when confidence is exactly 0.6' do
      expect(described_class.can_transform?(confidence: 0.6)).to be true
    end

    it 'returns true when confidence is above 0.6' do
      expect(described_class.can_transform?(confidence: 0.8)).to be true
    end

    it 'returns false when confidence is below 0.6' do
      expect(described_class.can_transform?(confidence: 0.59)).to be false
    end
  end

  describe '.can_self_modify?' do
    it 'returns true when confidence is exactly 0.8' do
      expect(described_class.can_self_modify?(confidence: 0.8)).to be true
    end

    it 'returns true when confidence is above 0.8' do
      expect(described_class.can_self_modify?(confidence: 0.95)).to be true
    end

    it 'returns false when confidence is below 0.8' do
      expect(described_class.can_self_modify?(confidence: 0.79)).to be false
    end
  end
end
