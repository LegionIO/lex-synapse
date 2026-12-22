# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/data/helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/conditioner/client'
require 'legion/extensions/transformer/client'

module Legion
  module Extensions
    module Synapse
      # Optional LegionIO/lex-tasker integration. Standalone clients need neither host.
      module Integration
        @event_mutex = Mutex.new

        class << self
          include Legion::Logging::Helper
          include Legion::Data::Helper

          def evaluate_relationship(relationship_id:, payload:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Data::Model::Synapse::Synapse.first(relationship_id: relationship_id)
            log.debug { "evaluate_relationship relationship_id=#{relationship_id} wrapped=#{!synapse.nil?}" }
            return { wrapped: false } unless synapse

            client = Legion::Extensions::Synapse::Client.new(
              conditioner_client: Legion::Extensions::Conditioner::Client.new,
              transformer_client: Legion::Extensions::Transformer::Client.new
            )
            evaluation = client.evaluate(synapse_id: synapse.id, payload: payload)
            allowed = evaluation[:success] == true && evaluation[:passed] == true
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("evaluate_relationship relationship_id=#{relationship_id} synapse_id=#{synapse.id} allowed=#{allowed} duration_ms=#{elapsed}")
            evaluation.merge(wrapped: true, allowed: allowed)
          end

          def attach_task(signal_id:, task_id:, runner_class:, function:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            log.debug { "attach_task signal_id=#{signal_id} task_id=#{task_id} runner=#{runner_class} function=#{function}" }
            return unless signal_id

            raise ArgumentError, 'task_id is required' if task_id.nil?
            raise ArgumentError, 'target runner and function are required' if runner_class.to_s.empty? || function.to_s.empty?

            identity = { task_id: task_id, target_runner_class: runner_class.to_s, target_function: function.to_s }
            updated = Legion::Data::Model::Synapse::SynapseSignal.where(id: signal_id)
                                                                 .where(Sequel.|({ task_id: nil, downstream_outcome: nil },
                                                                                 identity)).update(identity)
            if updated.zero?
              log.warn("attach_task rejected signal_id=#{signal_id} task_id=#{task_id} reason=missing_or_conflicting_signal")
              raise Sequel::Error, 'evaluation signal is missing or already correlated to another task'
            end

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("attach_task signal_id=#{signal_id} task_id=#{task_id} duration_ms=#{elapsed}")
            { success: true, signal_id: signal_id, task_id: task_id }
          end

          def record_outcome(task_id:, outcome:, runner_class:, function:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            raise ArgumentError, 'invalid task outcome' unless %i[success failed].include?(outcome)

            log.debug { "record_outcome task_id=#{task_id} outcome=#{outcome} runner=#{runner_class} function=#{function}" }
            return { recorded: 0 } unless task_id

            # The optional host can emit events before connecting Data or after shutdown.
            return { recorded: 0 } unless data_connected?

            model = Legion::Data::Model::Synapse::SynapseSignal
            recorded = 0
            model.where(task_id: task_id, downstream_outcome: nil,
                        target_runner_class: runner_class.to_s, target_function: function.to_s).all.each do |signal|
              if outcome == :failed
                result = Legion::Extensions::Synapse::Client.new.handle_pain(
                  synapse_id: signal.synapse_id, task_id: task_id, signal_id: signal.id
                )
                recorded += 1 if result[:success] && !result[:duplicate]
              else
                recorded += record_success(signal: signal)
              end
            end
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if recorded.positive?
              log.info("record_outcome task_id=#{task_id} outcome=#{outcome} recorded=#{recorded} duration_ms=#{elapsed}")
            else
              log.debug { "record_outcome no matching unclaimed signals task_id=#{task_id} duration_ms=#{elapsed}" }
            end
            { recorded: recorded }
          end

          def install_events!(events:, **)
            @event_mutex.synchronize do
              return if @event_bus.equal?(events)

              @event_bus = events
              events.on('task.failed') { |event| record_outcome(**event, outcome: :failed) }
              events.on('task.completed') { |event| record_outcome(**event, outcome: :success) }
            end
          end

          private

          def record_success(signal:)
            # Only the outcome claim and its confidence credit are atomic; pain/revert
            # never run within an outer outcome transaction.
            signal.db.transaction do
              changed = Legion::Data::Model::Synapse::SynapseSignal.where(id: signal.id, downstream_outcome: nil).update(
                downstream_outcome: 'success', success_credit_pending: false
              )
              if changed.positive? && signal.success_credit_pending
                synapse = Legion::Data::Model::Synapse::Synapse[signal.synapse_id]
                Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: :success)
              end
              changed
            end
          end
        end
      end
    end
  end
end

# Events belongs to the optional LegionIO host, not the standalone extension dependencies.
Legion::Extensions::Synapse::Integration.install_events!(events: Legion::Events) if defined?(Legion::Events)
