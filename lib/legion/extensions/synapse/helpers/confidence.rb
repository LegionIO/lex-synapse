# frozen_string_literal: true

require 'legion/extensions/synapse/settings'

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

          class << self
            # Only reports linked to verified work by the learning layer enter
            # this estimate. A related topic contributes less than one vote in
            # aggregate and cannot override a direct rejection on this topic.
            def reported_benefit(reports:, **)
              policy = Legion::Extensions::Synapse::Settings.section(name: :confidence)
              history = benefit_reports(reports)
              # A recent run of other topics cannot erase a direct rejection.
              latest = history.reverse_each.find { |row| row[:matched] }
              rows = history.last(policy[:max_report_history])
              same, other = rows.partition { |row| row[:matched] }
              transfer = policy[:related_topic_weight].to_f / (1 + other.size)
              successes = same.count { |row| row[:success] } + (transfer * other.count { |row| row[:success] })
              prior = policy[:report_prior_weight]
              estimate = (prior + successes) / ((2 * prior) + same.size + (transfer * other.size))
              { estimate: estimate.round(6), reports: rows.size, same_topic: same.size,
                helpful: rows.count { |row| row[:success] }, declined: latest&.fetch(:success) == false }
            end

            def starting_score(origin, **)
              policy = Legion::Extensions::Synapse::Settings.section(name: :confidence)
              policy[:starting_scores].fetch(origin.to_sym, policy[:unknown_origin_score])
            end

            def adjust(confidence, event, consecutive_successes: 0, **)
              policy = Legion::Extensions::Synapse::Settings.section(name: :confidence)
              delta = policy[:adjustments].fetch(event, 0)
              result = confidence + delta
              result += policy[:adjustments][:consecutive_bonus] if event == :success && consecutive_successes > policy[:consecutive_bonus_threshold]
              new_confidence = clamp(result)
              Legion::Events.emit('synapse.confidence_update', delta: delta, event: event, new_confidence: new_confidence) if defined?(Legion::Events)
              new_confidence
            end

            def decay(confidence, hours: 1, **)
              rate = Legion::Extensions::Synapse::Settings.section(name: :confidence)[:decay_rate]
              clamp(confidence * (rate**hours))
            end

            # Arithmetic uses the current stored values, never a caller's stale snapshot.
            def adjust_persisted(synapse:, event:, **)
              policy = Legion::Extensions::Synapse::Settings.section(name: :confidence)
              delta = policy[:adjustments].fetch(event)
              streak = event == :success ? Sequel[:consecutive_successes] + 1 : 0
              adjustment = delta
              adjustment += Sequel.case({ (streak > policy[:consecutive_bonus_threshold]) => policy[:adjustments][:consecutive_bonus] }, 0) if event == :success
              confidence = Sequel[:confidence] + adjustment
              clamped = Sequel.case({ (confidence < 0.0) => 0.0, (confidence > 1.0) => 1.0 }, confidence)
              synapse.class.where(id: synapse.id).update(confidence: clamped, consecutive_successes: streak)
              synapse.refresh
              Legion::Events.emit('synapse.confidence_update', delta: delta, event: event, new_confidence: synapse.confidence) if defined?(Legion::Events)
              synapse.confidence
            end

            def autonomy_mode(confidence, **)
              return :observe unless confidence.is_a?(Numeric) && confidence.real? && confidence.between?(0.0, 1.0)

              limits = Legion::Extensions::Synapse::Settings.section(name: :confidence)[:autonomy_thresholds]
              return :autonomous if confidence >= limits[:autonomous]
              return :transform if confidence >= limits[:transform]
              return :filter if confidence >= limits[:filter]

              :observe
            end

            def can_filter?(confidence, **)
              autonomy_mode(confidence) != :observe
            end

            def can_transform?(confidence, **)
              %i[transform autonomous].include?(autonomy_mode(confidence))
            end

            def can_self_modify?(confidence, **)
              autonomy_mode(confidence) == :autonomous
            end

            private

            def benefit_reports(reports)
              capacity = Legion::Extensions::Synapse::Settings::REPORT_CAPACITY
              return [] unless reports.is_a?(Array) && reports.size <= capacity

              rows = reports.select do |row|
                row.is_a?(Hash) && row.size == 4 && row[:id].is_a?(String) && row[:id].bytesize == 64 && row[:id].ascii_only? &&
                  row[:id].match?(/\A[0-9a-f]{64}\z/) && row[:order].is_a?(Integer) && row[:order].between?(0, capacity - 1) &&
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
