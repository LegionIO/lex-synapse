# frozen_string_literal: true

require 'legion/extensions/synapse/settings'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Homeostasis
          extend Legion::Settings::Helper

          class << self
            def spike?(current_throughput, baseline_throughput, duration_seconds: 0, **)
              elevated?(current: current_throughput, baseline: baseline_throughput) && duration_seconds >= settings[:homeostasis][:spike_duration_seconds]
            end

            def elevated?(current:, baseline:, **)
              baseline.positive? && current > (baseline * settings[:homeostasis][:spike_multiplier])
            end

            def drought?(current_throughput, baseline_throughput, silent_seconds: 0, **)
              return false if baseline_throughput <= 0

              avg_interval = 60.0 / baseline_throughput
              current_throughput.zero? && silent_seconds >= (avg_interval * settings[:homeostasis][:drought_multiplier])
            end

            def update_baseline(current_baseline, new_sample, alpha: settings[:homeostasis][:baseline_alpha], **)
              raise ArgumentError, 'invalid extensions.synapse.homeostasis.baseline_alpha' unless (0.0..1.0).cover?(alpha)
              return new_sample if current_baseline.zero? || current_baseline == new_sample

              ((1 - alpha) * current_baseline) + (alpha * new_sample)
            end

            def should_dampen?(current_throughput, baseline_throughput, duration_seconds: 0, **)
              spike?(current_throughput, baseline_throughput, duration_seconds: duration_seconds)
            end

            def should_flag_for_review?(current_throughput, baseline_throughput, silent_seconds: 0, **)
              drought?(current_throughput, baseline_throughput, silent_seconds: silent_seconds)
            end
          end
        end
      end
    end
  end
end
