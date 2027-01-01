# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/settings'
require 'legion/extensions/synapse/data'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Confidence
          extend Legion::Logging::Helper
          extend Legion::Settings::Helper

          VALID_STATUSES = %w[active observing dampened].freeze
          EVALUABLE_STATUSES = %w[active observing].freeze
          VALID_ORIGINS = %w[explicit emergent seeded].freeze
          VALID_OUTCOMES = %w[success failed].freeze
          REPORT_FLAGS = [true, false].freeze

          # The optional LegionIO event bus is absent for standalone scoring.
          class << self
            # Only reports linked to verified work by the learning layer enter
            # this estimate. A related topic contributes less than one vote in
            # aggregate and cannot override a direct rejection on this topic.
            def reported_benefit(reports:, **)
              started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
              scoring = settings[:confidence]
              limit = scoring[:max_report_history]
              unless limit.is_a?(Integer) && limit.between?(1, Legion::Extensions::Synapse::REPORT_CAPACITY)
                raise ArgumentError, 'extensions.synapse.confidence.max_report_history must fit the receipt history'
              end

              validate_score!(name: :related_topic_weight, value: scoring[:related_topic_weight])
              prior = scoring[:report_prior_weight]
              unless prior.is_a?(Numeric) && prior.real? && prior.to_f.positive? && (prior.to_f * 2).finite?
                raise ArgumentError, 'extensions.synapse.confidence.report_prior_weight requires a positive finite prior'
              end

              log.debug { "reported_benefit window_limit=#{limit} related_weight=#{scoring[:related_topic_weight]}" }
              history = benefit_reports(reports)
              # A recent run of other topics cannot erase a direct rejection.
              latest = history.reverse_each.find { |row| row[:matched] }
              rows = history.last(limit)
              result = benefit_estimate(rows: rows, latest: latest, scoring: scoring, prior: prior)
              elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
              if rows.empty?
                log.debug { "reported_benefit neutral reason=no_verified_reports duration_ms=#{elapsed}" }
              else
                log.info("reported_benefit reports=#{rows.size} same_topic=#{result[:same_topic]} helpful=#{result[:helpful]} " \
                         "declined=#{result[:declined]} estimate=#{result[:estimate]} duration_ms=#{elapsed}")
              end
              result
            end

            def starting_score(origin:, **)
              scoring = settings[:confidence]
              if VALID_ORIGINS.include?(origin.to_s)
                scores = scoring[:starting_scores]
                raise ArgumentError, 'extensions.synapse.confidence.starting_scores must be a mapping' unless scores.is_a?(Hash)

                score = scores[origin.to_sym]
                validate_score!(name: "starting_scores.#{origin}", value: score)
              else
                score = scoring[:unknown_origin_score]
                validate_score!(name: :unknown_origin_score, value: score)
              end
              log.debug { "starting_score origin=#{origin} confidence=#{score}" }
              score.to_f
            end

            def adjust(confidence:, event:, consecutive_successes: 0, **)
              scoring = settings[:confidence]
              delta = 0
              if %i[success failure validation_failure consecutive_bonus].include?(event)
                validate_adjustment!(scoring, event)
                delta = scoring[:adjustments][event]
              end
              new_confidence = adjusted_score(confidence: confidence, delta: delta, event: event, streak: consecutive_successes, scoring: scoring)
              log.debug { "adjust event=#{event} streak=#{consecutive_successes} before=#{confidence} after=#{new_confidence}" }
              Legion::Events.emit('synapse.confidence_update', delta: delta, event: event, new_confidence: new_confidence) if defined?(Legion::Events)
              new_confidence
            end

            def decay(confidence:, hours: 1, **)
              rate = settings[:confidence][:decay_rate]
              validate_score!(name: :decay_rate, value: rate)
              decayed = clamp(confidence * (rate**hours))
              log.debug { "decay hours=#{hours} before=#{confidence} after=#{decayed}" }
              decayed
            end

            # Arithmetic uses the current stored values, never a caller's stale snapshot.
            def adjust_persisted(synapse:, event:, **)
              scoring = settings[:confidence]
              raise ArgumentError, 'invalid confidence event' unless %i[success failure validation_failure].include?(event)

              validate_adjustment!(scoring, event)
              delta = scoring[:adjustments][event]
              model = Legion::Extensions::Synapse::Data::Model::Synapse
              options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
              model.db.transaction(**options) do
                row = model.where(id: synapse.id)
                current = row.for_update.first!
                streak = event == :success ? current.consecutive_successes + 1 : 0
                score = adjusted_score(confidence: current.confidence, delta: delta, event: event, streak: streak, scoring: scoring)
                row.update(confidence: score, consecutive_successes: streak)
                synapse.refresh
              end
              log.debug { "adjust_persisted synapse_id=#{synapse.id} event=#{event} confidence=#{synapse.confidence}" }
              Legion::Events.emit('synapse.confidence_update', delta: delta, event: event, new_confidence: synapse.confidence) if defined?(Legion::Events)
              synapse.confidence
            end

            def autonomy_mode(confidence:, **)
              unless confidence.is_a?(Numeric) && confidence.real? && confidence.between?(0.0, 1.0)
                log.warn('autonomy_mode using observe because confidence is invalid')
                return :observe
              end

              limits = settings[:confidence][:autonomy_thresholds]
              raise ArgumentError, 'extensions.synapse.confidence.autonomy_thresholds must be a mapping' unless limits.is_a?(Hash)

              %i[filter transform autonomous].each { |key| validate_score!(name: "autonomy_thresholds.#{key}", value: limits[key]) }
              unless limits[:filter].positive? && limits[:filter] < limits[:transform] && limits[:transform] < limits[:autonomous]
                raise ArgumentError, 'extensions.synapse.confidence.autonomy_thresholds must increase from filter to transform to autonomous'
              end

              mode = if confidence >= limits[:autonomous]
                       :autonomous
                     elsif confidence >= limits[:transform]
                       :transform
                     elsif confidence >= limits[:filter]
                       :filter
                     else
                       :observe
                     end
              log.debug { "autonomy_mode confidence=#{confidence} mode=#{mode}" }
              mode
            end

            def can_filter?(confidence:, **)
              autonomy_mode(confidence: confidence) != :observe
            end

            def can_transform?(confidence:, **)
              %i[transform autonomous].include?(autonomy_mode(confidence: confidence))
            end

            def can_self_modify?(confidence:, **)
              autonomy_mode(confidence: confidence) == :autonomous
            end

            def validate_score!(name:, value:, range: 0.0..1.0, **)
              return if value.is_a?(Numeric) && value.real? && value.finite? && range.cover?(value)

              raise ArgumentError, "extensions.synapse.confidence.#{name} must be a finite number in #{range}"
            end

            private

            # Apply the configured decimal change exactly before converting back
            # to the stored Float. A tolerance would promote genuinely lower scores.
            def adjusted_score(confidence:, delta:, event:, streak:, scoring:)
              result = Rational(confidence.to_s) + Rational(delta.to_s)
              result += Rational(scoring[:adjustments][:consecutive_bonus].to_s) if event == :success && streak > scoring[:consecutive_bonus_threshold]
              clamp(result.to_f)
            end

            def benefit_estimate(rows:, latest:, scoring:, prior:)
              same, other = rows.partition { |row| row[:matched] }
              transfer = scoring[:related_topic_weight].to_f / (1 + other.size)
              successes = same.count { |row| row[:success] } + (transfer * other.count { |row| row[:success] })
              estimate = (prior.to_f + successes) / ((2 * prior.to_f) + same.size + (transfer * other.size))
              { estimate: estimate.round(6), reports: rows.size, same_topic: same.size,
                helpful: rows.count { |row| row[:success] }, declined: latest&.fetch(:success) == false }
            end

            def validate_adjustment!(scoring, event)
              adjustments = scoring[:adjustments]
              raise ArgumentError, 'extensions.synapse.confidence.adjustments must be a mapping' unless adjustments.is_a?(Hash)

              range = %i[failure validation_failure].include?(event) ? (-1.0..0.0) : (0.0..1.0)
              validate_score!(name: "adjustments.#{event}", value: adjustments[event], range: range)
              return unless event == :success

              threshold = scoring[:consecutive_bonus_threshold]
              unless threshold.is_a?(Integer) && !threshold.negative?
                raise ArgumentError, 'extensions.synapse.confidence.consecutive_bonus_threshold must be a nonnegative integer'
              end

              validate_score!(name: 'adjustments.consecutive_bonus', value: adjustments[:consecutive_bonus])
            end

            def benefit_reports(reports)
              capacity = Legion::Extensions::Synapse::REPORT_CAPACITY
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
