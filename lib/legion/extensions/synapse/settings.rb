# frozen_string_literal: true

require 'legion/settings'

module Legion
  module Extensions
    module Synapse
      # The learning layer numbers receipts in a fixed 128-entry wire format.
      # A smaller scoring window must not change the accepted order indices.
      REPORT_CAPACITY = 128

      def self.default_settings(**)
        {
          confidence: {
            max_report_history:          REPORT_CAPACITY,
            related_topic_weight:        1.0,
            report_prior_weight:         1.0,
            unknown_origin_score:        0.5,
            starting_scores:             { explicit: 0.7, emergent: 0.3, seeded: 0.5 },
            adjustments:                 { success: 0.02, failure: -0.05, validation_failure: -0.03, consecutive_bonus: 0.05 },
            consecutive_bonus_threshold: 50,
            decay_rate:                  0.998,
            autonomy_thresholds:         { filter: 0.3, transform: 0.6, autonomous: 0.8 },
            elevated_pain_threshold:     0.3
          },
          proposals:  {
            enabled:                 true,
            reactive:                true,
            proactive:               true,
            proactive_interval:      300,
            max_per_run:             3,
            llm_engine_options:      { temperature: 0.3, max_tokens: 1024 },
            success_rate_threshold:  0.8,
            payload_drift_threshold: 0.2,
            dedup_window_hours:      24
          },
          challenge:  {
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
          }
        }
      end
    end
  end
end

# Standalone and pre-discovery scoring needs the same defaults as host autobuild.
Legion::Settings.get.load_module_settings(extensions: { synapse: Legion::Extensions::Synapse.default_settings })
