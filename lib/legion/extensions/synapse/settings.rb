# frozen_string_literal: true

require 'legion/settings'
require 'legion/settings/helper'

module Legion
  module Extensions
    module Synapse
      module Settings
        extend Legion::Settings::Helper

        # Self and Learning supply a bounded history with original order
        # indices. A smaller scoring window must not change that wire format.
        REPORT_CAPACITY = 128

        CONFIDENCE = {
          max_report_history:          REPORT_CAPACITY,
          related_topic_weight:        1.0,
          report_prior_weight:         1.0,
          unknown_origin_score:        0.5,
          starting_scores:             { explicit: 0.7, emergent: 0.3, seeded: 0.5 }.freeze,
          adjustments:                 { success: 0.02, failure: -0.05, validation_failure: -0.03, consecutive_bonus: 0.05 }.freeze,
          consecutive_bonus_threshold: 50,
          decay_rate:                  0.998,
          autonomy_thresholds:         { filter: 0.3, transform: 0.6, autonomous: 0.8 }.freeze,
          elevated_pain_threshold:     0.3
        }.freeze

        PROPOSALS = {
          enabled:                 true,
          reactive:                true,
          proactive:               true,
          proactive_interval:      300,
          max_per_run:             3,
          llm_engine_options:      { temperature: 0.3, max_tokens: 1024 },
          success_rate_threshold:  0.8,
          payload_drift_threshold: 0.2,
          dedup_window_hours:      24
        }.freeze

        CHALLENGE = {
          enabled:                         true,
          impact_threshold:                0.3,
          auto_accept_threshold:           0.85,
          auto_reject_threshold:           0.15,
          llm_engine_options:              { temperature: 0.2, max_tokens: 512 },
          outcome_observation_window:      50,
          max_per_cycle:                   5,
          review_max_attempts:             3,
          review_retry_seconds:            300,
          review_max_retry_seconds:        3600,
          challenger_starting_confidence:  0.5,
          challenger_correct_adjustment:   0.05,
          challenger_incorrect_adjustment: -0.08
        }.freeze

        class << self
          def segments(**) = [:synapse]

          def section(name:, **)
            defaults = Legion::Extensions::Synapse.default_settings.fetch(name)
            configured = settings[name]
            return defaults unless configured.is_a?(Hash)
            return defaults.merge(configured) unless name == :confidence

            confidence_policy(defaults, configured)
          end

          private

          def confidence_policy(values, configured)
            limit = configured[:max_report_history]
            values[:max_report_history] = limit if limit.is_a?(Integer) && limit.between?(1, REPORT_CAPACITY)
            streak = configured[:consecutive_bonus_threshold]
            values[:consecutive_bonus_threshold] = streak if streak.is_a?(Integer) && streak >= 0

            prior = finite_number(configured[:report_prior_weight])
            values[:report_prior_weight] = prior if prior&.positive? && (prior * 2).finite?
            %i[related_topic_weight unknown_origin_score decay_rate elevated_pain_threshold].each do |key|
              number = finite_number(configured[key])
              values[key] = number if number&.between?(0, 1)
            end

            apply_scores(values[:starting_scores], configured[:starting_scores])
            apply_scores(values[:adjustments], configured[:adjustments])
            apply_thresholds(values[:autonomy_thresholds], configured[:autonomy_thresholds])
            values
          end

          def finite_number(value)
            return unless value.is_a?(Numeric) && value.real? && value.finite?

            number = value.to_f
            number if number.finite?
          end

          def apply_scores(scores, overrides)
            return unless overrides.is_a?(Hash)

            scores.each_key do |key|
              number = finite_number(overrides[key])
              range = %i[failure validation_failure].include?(key) ? (-1.0..0.0) : (0.0..1.0)
              scores[key] = number if number && range.cover?(number)
            end
          end

          # Validate the boundaries together so a partial override cannot
          # collapse or reverse a capability tier.
          def apply_thresholds(thresholds, overrides)
            return unless overrides.is_a?(Hash)

            proposed = thresholds.merge(overrides.slice(*thresholds.keys)).transform_values { |value| finite_number(value) }
            filter, transform, autonomous = proposed.values_at(:filter, :transform, :autonomous)
            return unless proposed.values.all? && filter.positive? && filter < transform && transform < autonomous && autonomous <= 1.0

            thresholds.replace(proposed)
          end
        end
      end

      def self.default_settings(**)
        {
          confidence: Legion::Extensions::Synapse::Settings::CONFIDENCE.transform_values(&:dup),
          proposals:  Legion::Extensions::Synapse::Settings::PROPOSALS.dup,
          challenge:  Legion::Extensions::Synapse::Settings::CHALLENGE.dup
        }
      end
    end
  end
end
