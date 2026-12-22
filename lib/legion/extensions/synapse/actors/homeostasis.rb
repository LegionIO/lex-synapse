# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/homeostasis'

module Legion
  module Extensions
    module Synapse
      module Actor
        class Homeostasis < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Data::Helper
          include Legion::Settings::Helper

          def runner_class = self.class

          def time
            interval = settings[:homeostasis][:interval_seconds]
            unless interval.is_a?(Numeric) && interval.real? && interval.finite? && interval.positive?
              log.warn("homeostasis invalid interval_seconds=#{interval}")
              raise ArgumentError, 'extensions.synapse.homeostasis.interval_seconds must be positive'
            end

            log.debug { "homeostasis interval_seconds=#{interval}" }
            interval
          end

          def use_runner? = false
          def check_subtask? = false
          def generate_task? = false

          def action(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            unless data_connected?
              log.warn('homeostasis skipped reason=no_data')
              return { status: :skipped, reason: :no_data }
            end

            results = { spikes: 0, droughts: 0, updated: 0 }

            window_seconds = settings[:homeostasis][:window_seconds]
            log.debug { "homeostasis window_seconds=#{window_seconds}" }
            return results unless window_seconds.positive?

            cutoff = Time.now - window_seconds
            signal_model = Legion::Data::Model::Synapse::SynapseSignal
            synapse_model = Legion::Data::Model::Synapse::Synapse

            # Count signals for the entire window in one query.
            signal_counts = signal_model.where { created_at > cutoff }
                                        .group_and_count(:synapse_id)
                                        .as_hash(:synapse_id, :count)

            # Include new zero baselines so the first traffic window can initialize the EWMA
            active_synapses = synapse_model.where(status: 'active')
                                           .all
            log.debug { "homeostasis active=#{active_synapses.size}" }
            return results if active_synapses.empty?

            # Collect updates in memory, then apply in a single batch to avoid connection churn
            updates = []

            active_synapses.each do |synapse|
              baseline = synapse.baseline_throughput
              # Convert raw count in the window to signals/minute for apples-to-apples comparison
              current  = (signal_counts.fetch(synapse.id, 0).to_f / window_seconds) * 60.0

              if Legion::Extensions::Synapse::Helpers::Homeostasis.spike?(current, baseline, duration_seconds: window_seconds)
                results[:spikes] += 1
              elsif Legion::Extensions::Synapse::Helpers::Homeostasis.drought?(current, baseline, silent_seconds: window_seconds)
                results[:droughts] += 1
              end

              new_baseline = Legion::Extensions::Synapse::Helpers::Homeostasis.update_baseline(baseline, current)
              next if new_baseline == baseline

              updates << { synapse_id: synapse.id, baseline_throughput: new_baseline }
              results[:updated] += 1
            end

            update_baselines(synapse_model, updates) unless updates.empty?

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if results[:spikes].positive? || results[:droughts].positive?
              log.warn("homeostasis spikes=#{results[:spikes]} droughts=#{results[:droughts]} window_seconds=#{window_seconds}")
            end
            log.info("homeostasis active=#{active_synapses.size} updated=#{results[:updated]} duration_ms=#{elapsed}")
            results
          end

          private

          def update_baselines(synapse_model, updates)
            synapse_model.db.transaction do
              updates.each do |u|
                synapse_model.where(id: u[:synapse_id]).update(baseline_throughput: u[:baseline_throughput])
              end
            end
          end
        end
      end
    end
  end
end
