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
          enabled:          true,
          routing_strategy: 'direct',
          crystallize:      crystallize_defaults,
          workflow_review:  { enabled: true, issue_references: true, issue_scan_limit: 512, history_limit: 256,
                              window_seconds: 604_800, min_failures: 2, max_checks: 5, citation_limit: 4 },
          pain:             { consecutive_failure_threshold: 3, dampening_window_seconds: 300, minimum_baseline_signals: 5, dampening_multiplier: 2.0 },
          homeostasis:      {
            interval_seconds: 30, window_seconds: 60, baseline_alpha: 0.1,
            spike_multiplier: 3.0, spike_duration_seconds: 60, drought_multiplier: 10.0
          },
          blast_radius:     {
            interval_seconds: 1800,
            multipliers:      { low: 1.0, med: 1.5, high: 2.0, critical: 3.0, unknown: 1.0 },
            thresholds:       {
              critical: { depth: 5, downstream: 25, throughput: 500 },
              high:     { depth: 3, downstream: 10, throughput: 100 },
              med:      { depth: 1, downstream: 3 }
            }
          },
          knowledge:        {
            promotion_confidence_threshold: 0.9, stability_hours: 24, publish: true,
            seed_confidence_threshold: 0.7, query: 'synapse routing patterns', retrieval_limit: 100
          },
          confidence:       {
            decay_interval_seconds: 3600, decay_rate: 0.998, replay_trend_threshold: 0.5,
            max_report_history: REPORT_CAPACITY, related_topic_weight: 1.0, report_prior_weight: 1.0,
            starting_scores: { explicit: 0.7, emergent: 0.3, seeded: 0.5 }, unknown_origin_score: 0.5,
            adjustments: { success: 0.02, failure: -0.05, validation_failure: -0.03, consecutive_bonus: 0.05 },
            consecutive_bonus_threshold: 50, elevated_pain_threshold: 0.3,
            autonomy_thresholds: { filter: 0.3, transform: 0.6, autonomous: 0.8 }
          },
          proposals:        {
            enabled: true, reactive: true, proactive: true, proactive_interval: 300, max_per_run: 3,
            minimum_sample_size: 10, success_sample_limit: 100, drift_sample_limit: 50, routing_sample_limit: 50,
            pain_correlation_threshold: 3, failure_context_limit: 10,
            llm_engine_options: { temperature: 0.3, max_tokens: 1024 },
            success_rate_threshold: 0.8, payload_drift_threshold: 0.2, dedup_window_hours: 24
          },
          challenge:        {
            enabled: true, interval_seconds: 60, max_per_cycle: 5, impact_threshold: 0.3,
            impact_weights: { llm_transform: 0.7, transform_mutation: 0.5, attention_mutation: 0.6, route_change: 0.8, unknown: 0.5 },
            minimum_baseline_throughput: 1.0, maximum_throughput_factor: 2.0, confidence_impact_scale: 0.1,
            outcome_observation_window: 50, outcome_success_threshold: 0.7, challenger_history_limit: 20,
            auto_accept_threshold: 0.85, auto_reject_threshold: 0.15,
            llm_engine_options: { temperature: 0.2, max_tokens: 512 }, reasoning_limit: 200,
            review_max_attempts: 3, review_retry_seconds: 300, review_max_retry_seconds: 3600, review_timeout_seconds: 300,
            challenger_starting_confidence: 0.5, challenger_correct_adjustment: 0.05, challenger_incorrect_adjustment: -0.08
          }
        }
      end

      def self.crystallize_defaults
        { enabled: true, interval_seconds: 300, emergence_threshold: 20, traffic_sample_limit: 1000, outcome_recovery_limit: 50,
          relationship_ids: [] }
      end
      private_class_method :crystallize_defaults
    end
  end
end

# Standalone and pre-discovery scoring needs the same defaults as host autobuild.
Legion::Settings.get.load_module_settings(extensions: { synapse: Legion::Extensions::Synapse.default_settings })
