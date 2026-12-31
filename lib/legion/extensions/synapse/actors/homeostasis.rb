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
            previous = @rate_sample
            @rate_sample = nil
            unless data_connected?
              log.warn('homeostasis skipped reason=no_data')
              return { status: :skipped, reason: :no_data }
            end

            results = { spikes: 0, droughts: 0, updated: 0 }

            policy = settings[:homeostasis]
            window_seconds = policy[:window_seconds]
            log.debug { "homeostasis window_seconds=#{window_seconds}" }
            return results unless window_seconds.positive?

            signal_model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
            cutoff = signal_model.instant(value: Time.now - window_seconds)
            synapse_model = Legion::Extensions::Synapse::Data::Model::Synapse

            # Count signals for the entire window in one query.
            signal_counts = signal_model.where { created_at > cutoff }
                                        .group_and_count(:synapse_id)
                                        .as_hash(:synapse_id, :count)

            # Include new zero baselines so the first traffic window can initialize the EWMA
            active_synapses = synapse_model.where(status: 'active')
                                           .all
            log.debug { "homeostasis active=#{active_synapses.size}" }
            return results if active_synapses.empty?

            starts = previous_starts(previous: previous, at: started, policy: policy)
            sample = { at: started, policy: policy.dup, spikes: {}, droughts: {} }
            updates = baseline_updates(synapses: active_synapses, counts: signal_counts, starts: starts, sample: sample, results: results)
            update_baselines(synapse_model, updates) unless updates.empty?
            results[:updated] = updates.size
            @rate_sample = sample unless sample[:spikes].empty? && sample[:droughts].empty?

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if results[:spikes].positive? || results[:droughts].positive?
              log.warn("homeostasis spikes=#{results[:spikes]} droughts=#{results[:droughts]} window_seconds=#{window_seconds}")
            end
            log.info("homeostasis active=#{active_synapses.size} updated=#{results[:updated]} duration_ms=#{elapsed}")
            results
          end

          private

          def baseline_updates(synapses:, counts:, starts:, sample:, results:, **)
            window_seconds = sample[:policy][:window_seconds]
            synapses.filter_map do |synapse|
              baseline = synapse.baseline_throughput
              current = (counts.fetch(synapse.id, 0).to_f / window_seconds) * 60.0
              alarm = observe_rate(key: [synapse.id, synapse.version], current: current, baseline: baseline, starts: starts, sample: sample)
              results[alarm] += 1 if alarm

              new_baseline = Legion::Extensions::Synapse::Helpers::Homeostasis.update_baseline(baseline, current)
              next if new_baseline == baseline

              { synapse_id: synapse.id, baseline_throughput: new_baseline }
            end
          end

          # Allow normal scheduler jitter. A missed interval breaks the observation.
          def previous_starts(previous:, at:, policy:, **)
            return {} unless previous && previous[:policy] == policy

            gap = (at - previous[:at]) / 1000.0
            return {} unless gap.positive? && gap < 2 * policy[:interval_seconds]

            # Silence cannot be inferred across an unobserved gap.
            { spikes: previous[:spikes], droughts: gap <= policy[:window_seconds] ? previous[:droughts] : {} }
          end

          def observe_rate(key:, current:, baseline:, starts:, sample:, **)
            if Legion::Extensions::Synapse::Helpers::Homeostasis.elevated?(current: current, baseline: baseline)
              first = starts.dig(:spikes, key) || sample[:at]
              sample[:spikes][key] = first
              return :spikes if (sample[:at] - first) / 1000.0 >= sample[:policy][:spike_duration_seconds]
            elsif current.zero?
              # An empty window proves that much silence. Keep its initial
              # rate so the falling EWMA cannot move the threshold away.
              quiet = starts.dig(:droughts, key) || { at: sample[:at], baseline: baseline }
              return unless quiet[:baseline].positive?

              sample[:droughts][key] = quiet
              silent_seconds = sample[:policy][:window_seconds] + ((sample[:at] - quiet[:at]) / 1000.0)
              return :droughts if Legion::Extensions::Synapse::Helpers::Homeostasis.drought?(current, quiet[:baseline], silent_seconds: silent_seconds)
            end
            nil
          end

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
