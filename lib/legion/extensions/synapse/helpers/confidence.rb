# frozen_string_literal: true

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Confidence
          VALID_STATUSES = %w[active observing dampened].freeze
          EVALUABLE_STATUSES = %w[active observing].freeze
          VALID_ORIGINS = %w[explicit emergent seeded].freeze
          VALID_OUTCOMES = %w[success failed].freeze
          REPORT_FLAGS = [true, false].freeze
          MAX_REPORT_HISTORY = 128

          STARTING_SCORES = { explicit: 0.7, emergent: 0.3, seeded: 0.5 }.freeze
          ADJUSTMENTS = {
            success:            0.02,
            failure:            -0.05,
            validation_failure: -0.03,
            consecutive_bonus:  0.05
          }.freeze
          DECAY_RATE = 0.998
          CONSECUTIVE_BONUS_THRESHOLD = 50

          AUTONOMY_RANGES = {
            observe:    0.0...0.3,
            filter:     0.3...0.6,
            transform:  0.6...0.8,
            autonomous: 0.8..1.0
          }.freeze

          class << self
            # Only reports linked to verified work by the learning layer enter
            # this estimate. A related topic contributes less than one vote in
            # aggregate and cannot override a direct rejection on this topic.
            def reported_benefit(reports:, **)
              rows = benefit_reports(reports)
              same, other = rows.partition { |row| row[:matched] }
              transfer = 1.0 / (1 + other.size)
              successes = same.count { |row| row[:success] } + (transfer * other.count { |row| row[:success] })
              estimate = (1.0 + successes) / (2.0 + same.size + (transfer * other.size))
              { estimate: estimate.round(6), reports: rows.size, same_topic: same.size,
                helpful: rows.count { |row| row[:success] }, declined: same.last&.fetch(:success) == false }
            end

            def starting_score(origin)
              STARTING_SCORES.fetch(origin.to_sym, 0.5)
            end

            def adjust(confidence, event, consecutive_successes: 0)
              delta = ADJUSTMENTS.fetch(event, 0)
              result = confidence + delta
              result += ADJUSTMENTS[:consecutive_bonus] if event == :success && consecutive_successes > CONSECUTIVE_BONUS_THRESHOLD
              new_confidence = clamp(result)
              Legion::Events.emit('synapse.confidence_update', delta: delta, event: event, new_confidence: new_confidence) if defined?(Legion::Events)
              new_confidence
            end

            def decay(confidence, hours: 1)
              clamp(confidence * (DECAY_RATE**hours))
            end

            # Arithmetic uses the current stored values, never a caller's stale snapshot.
            def adjust_persisted(synapse:, event:, **)
              delta = ADJUSTMENTS.fetch(event)
              streak = event == :success ? Sequel[:consecutive_successes] + 1 : 0
              adjustment = delta
              adjustment += Sequel.case({ (streak > CONSECUTIVE_BONUS_THRESHOLD) => ADJUSTMENTS[:consecutive_bonus] }, 0) if event == :success
              confidence = Sequel[:confidence] + adjustment
              clamped = Sequel.case({ (confidence < 0.0) => 0.0, (confidence > 1.0) => 1.0 }, confidence)
              synapse.class.where(id: synapse.id).update(confidence: clamped, consecutive_successes: streak)
              synapse.refresh
              Legion::Events.emit('synapse.confidence_update', delta: delta, event: event, new_confidence: synapse.confidence) if defined?(Legion::Events)
              synapse.confidence
            end

            def autonomy_mode(confidence)
              AUTONOMY_RANGES.each do |mode, range|
                return mode if range.include?(confidence)
              end
              :observe
            end

            def can_filter?(confidence)
              confidence >= 0.3
            end

            def can_transform?(confidence)
              confidence >= 0.6
            end

            def can_self_modify?(confidence)
              confidence >= 0.8
            end

            private

            def benefit_reports(reports)
              return [] unless reports.is_a?(Array) && reports.size <= MAX_REPORT_HISTORY

              rows = reports.select do |row|
                row.is_a?(Hash) && row.size == 4 && row[:id].is_a?(String) && row[:id].ascii_only? &&
                  row[:id].match?(/\A[0-9a-f]{64}\z/) && row[:order].is_a?(Integer) && row[:order].between?(0, MAX_REPORT_HISTORY - 1) &&
                  REPORT_FLAGS.include?(row[:success]) && REPORT_FLAGS.include?(row[:matched])
              end
              rows.sort_by { |row| row[:order] }.uniq { |row| row[:id] }
            end

            def clamp(value)
              value.clamp(0.0, 1.0)
            end
          end
        end
      end
    end
  end
end
