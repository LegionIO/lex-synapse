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
          max_report_history:   REPORT_CAPACITY,
          related_topic_weight: 1.0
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

        def self.segments(**) = [:synapse]

        def self.section(name:, **)
          defaults = Legion::Extensions::Synapse.default_settings.fetch(name)
          configured = settings[name]
          return defaults unless configured.is_a?(Hash)
          return defaults.merge(configured) unless name == :confidence

          values = defaults.merge(configured)
          limit = values[:max_report_history]
          weight = values[:related_topic_weight]
          values[:max_report_history] = defaults[:max_report_history] unless limit.is_a?(Integer) && limit.between?(1, REPORT_CAPACITY)
          valid_weight = weight.is_a?(Numeric) && weight.real? && weight.finite? && weight.between?(0, 1)
          values[:related_topic_weight] = defaults[:related_topic_weight] unless valid_weight
          values
        end
      end

      def self.default_settings(**)
        {
          confidence: Legion::Extensions::Synapse::Settings::CONFIDENCE.dup,
          proposals:  Legion::Extensions::Synapse::Settings::PROPOSALS.dup,
          challenge:  Legion::Extensions::Synapse::Settings::CHALLENGE.dup
        }
      end
    end
  end
end
