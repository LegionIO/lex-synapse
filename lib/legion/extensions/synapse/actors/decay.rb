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

            model = Legion::Extensions::Synapse::Data::Model::Synapse
            signals = Legion::Extensions::Synapse::Data::Model::SynapseSignal
            rate = settings[:confidence][:decay_rate]
            Legion::Extensions::Synapse::Helpers::Confidence.validate_score!(name: :decay_rate, value: rate)
            decayed = 0
            active_routes(model: model, signals: signals).each do |route|
              if route[:database_now] && route.last_decay_at && route.last_decay_at > route[:database_now]
                ahead = (route.last_decay_at - route[:database_now]).ceil
                log.warn("decay deferred synapse_id=#{route.id} reason=future_checkpoint ahead_seconds=#{ahead}")
                next
              end

              start = [route.created_at, route[:latest_signal], route.last_decay_at].compact.max
              observed = [now, route[:database_now]].compact.min
              hours = ((observed - start) / 3600).floor
              next unless hours.positive?

              changed = apply_decay(route: route, start: start, hours: hours, rate: rate, signals: signals)
              decayed += changed if route.confidence.positive?
            end

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if decayed.positive?
              log.info("decay updated=#{decayed} rate=#{rate} duration_ms=#{elapsed}")
            else
              log.debug { "decay no eligible routes duration_ms=#{elapsed}" }
            end
            { decayed: decayed }
          end

          private

          # One snapshot for all active routes. PostgreSQL returns the same
          # instants to every worker, including the database clock as an upper bound.
          def active_routes(model:, signals:)
            latest = signals.where(synapse_id: Sequel[model.table_name][:id]).select(:created_at).reverse_order(:created_at).limit(1)
            rows = model.where(status: 'active')
            return rows.select_append(latest.as(:latest_signal)) unless model.db.database_type == :postgres

            rows.select(:id, :confidence, Sequel::CURRENT_TIMESTAMP.as(:database_now),
                        Sequel.cast(:created_at, :timestamptz).as(:created_at),
                        Sequel.cast(:last_decay_at, :timestamptz).as(:last_decay_at),
                        Sequel.cast(latest, :timestamptz).as(:latest_signal))
          end

          def apply_decay(route:, start:, hours:, rate:, signals:)
            prior = signals.instant(value: route.last_decay_at)
            checkpoint = signals.instant(value: start + (hours * 3600))
            threshold = signals.instant(value: start)
            recent = signals.where(synapse_id: route.id).where { created_at > threshold }
            pending = Legion::Extensions::Synapse::Data::Model::Synapse.where(id: route.id, status: 'active', last_decay_at: prior)
            if signals.db.database_type == :postgres
              # The first copy of a repeated hour loses its offset on storage.
              # Leave the checkpoint intact until a later tick can catch up.
              stored = Sequel.cast(checkpoint, DateTime)
              pending = pending.where(Sequel.cast(stored, :timestamptz) => checkpoint)
            end
            pending.exclude(recent.exists).update(confidence: Sequel[:confidence] * (rate**hours), last_decay_at: checkpoint)
          end
        end
      end
    end
  end
end
