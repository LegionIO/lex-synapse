# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'

module Legion
  module Extensions
    module Synapse
      module Actor
        class Decay < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Data::Helper
          include Legion::Settings::Helper

          def runner_class = self.class

          def time
            interval = settings[:confidence][:decay_interval_seconds]
            unless interval.is_a?(Numeric) && interval.real? && interval.finite? && interval.positive?
              log.warn("decay invalid interval_seconds=#{interval}")
              raise ArgumentError, 'extensions.synapse.confidence.decay_interval_seconds must be positive'
            end

            log.debug { "decay interval_seconds=#{interval}" }
            interval
          end

          def use_runner? = false
          def check_subtask? = false
          def generate_task? = false

          def action(now: Time.now, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            unless data_connected?
              log.warn('decay skipped reason=no_data')
              return { status: :skipped, reason: :no_data }
            end

            model = Legion::Data::Model::Synapse::Synapse
            signals = Legion::Data::Model::Synapse::SynapseSignal
            rate = settings[:confidence][:decay_rate]
            Legion::Extensions::Synapse::Helpers::Confidence.validate_score!(name: :decay_rate, value: rate)
            decayed = 0
            model.where(status: 'active').each do |synapse|
              last_signal = signals.where(synapse_id: synapse.id).order(Sequel.desc(:created_at)).first&.created_at
              idle_start = [synapse.created_at, last_signal, synapse.last_decay_at].compact.max
              hours = ((now - idle_start) / 3600).floor
              next unless hours.positive?

              factor = rate**hours
              recent_activity = signals.where(synapse_id: synapse.id).where { created_at > idle_start }
              changed = model.where(id: synapse.id, status: 'active', last_decay_at: synapse.last_decay_at)
                             .exclude(recent_activity.exists)
                             .update(confidence: Sequel[:confidence] * factor, last_decay_at: idle_start + (hours * 3600))
              decayed += changed if synapse.confidence.positive?
            end

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if decayed.positive?
              log.info("decay updated=#{decayed} rate=#{rate} duration_ms=#{elapsed}")
            else
              log.debug { "decay no eligible routes duration_ms=#{elapsed}" }
            end
            { decayed: decayed }
          end
        end
      end
    end
  end
end
