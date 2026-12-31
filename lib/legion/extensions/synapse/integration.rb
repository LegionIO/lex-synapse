# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/data/helper'
require 'legion/settings/helper'
require 'legion/transport/task/protocol'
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
          include Legion::Settings::Helper

          def segments(**) = [:synapse]

          # Ruby retains extension constants and event listeners across host
          # reloads. Standalone Synapse has no LegionIO dispatch registry.
          def available?(**)
            return false unless data_connected?
            return false if settings[:enabled] == false
            return true unless defined?(Legion::Extensions.dispatch_allowed_for_runner?)
            return false unless Legion::Extensions.dispatch_allowed_for_runner?(Legion::Extensions::Synapse::Runners::Evaluate)

            connection = data_connection
            return true if connection && Legion::Extensions::Synapse::Data::Model::Synapse.db.equal?(connection) &&
                           Legion::Extensions::Synapse::Data::Model::SynapseSignal.db.equal?(connection)

            # An active but stale binding must be retried, never bypassed as
            # if the operator had elected to run an unwrapped relationship.
            raise Sequel::Error, 'Synapse models are not bound to the active Data connection'
          end

          def evaluate_relationship(relationship_id:, payload:, original_args: nil, evaluation_key: nil, review_task: nil, scope_mismatch: false, **)
            return { wrapped: false } if relationship_id.nil?

            unless available?
              # Tracked evaluations need an explicit denial without claiming the relationship.
              return { wrapped: false, allowed: false } if evaluation_key || review_task

              return { wrapped: false }
            end

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse.first(relationship_id: relationship_id)
            log.debug { "evaluate_relationship relationship_id=#{relationship_id} wrapped=#{!synapse.nil?}" }
            return { wrapped: false } unless synapse
            return { wrapped: true, allowed: false, reason: :scope_mismatch } if scope_mismatch == true

            if review_task || Legion::Extensions::Synapse::Helpers::RelationshipWrapper.review_route?(synapse: synapse.values)
              review = Legion::Extensions::Synapse::Helpers::WorkflowReview.new
              unless review.ready?(synapse: synapse.values, payload: payload, review_task: review_task, evaluation_key: evaluation_key)
                return { wrapped: true, allowed: false, reason: :unverified_review }
              end
            end

            client = Legion::Extensions::Synapse::Client.new(
              conditioner_client: Legion::Extensions::Conditioner::Client.new,
              transformer_client: Legion::Extensions::Transformer::Client.new
            )
            # Tasker evaluates conditions against results and exposes the prior
            # function's input separately. Leave the pass-through result intact.
            fields = { results: payload, args: payload, function_args: original_args || {} }
            # Before Tasker sent original_args, callers could already supply
            # these three fields themselves. Preserve their prepared envelope.
            input = if !payload.is_a?(Hash)
                      fields
                    elsif original_args.nil? && evaluation_key.nil?
                      fields.merge(payload)
                    else
                      payload.merge(fields)
                    end
            evaluation = client.evaluate(synapse_id: synapse.id, payload: payload, relationship_input: input, evaluation_key: evaluation_key)
            allowed = evaluation[:success] == true && evaluation[:passed] == true
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("evaluate_relationship relationship_id=#{relationship_id} synapse_id=#{synapse.id} allowed=#{allowed} duration_ms=#{elapsed}")
            evaluation.merge(wrapped: true, allowed: allowed)
          end

          def attach_task(signal_id:, task_id:, runner_class:, function:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            log.debug { "attach_task signal_id=#{signal_id} task_id=#{task_id} runner=#{runner_class} function=#{function}" }
            return unless signal_id
            raise Sequel::Error, 'Synapse is inactive for this delivery' unless available?

            raise ArgumentError, 'task_id is required' if task_id.nil?
            raise ArgumentError, 'target runner and function are required' if runner_class.to_s.empty? || function.to_s.empty?

            identity = { task_id: task_id, target_runner_class: runner_class.to_s, target_function: function.to_s }
            updated = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(id: signal_id)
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

          def record_outcome(task_id:, outcome:, runner_class:, function:, status: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            # The optional host can emit events before connecting Data or after shutdown.
            return { recorded: 0 } unless task_id && available?

            neutral = Legion::Extensions::Synapse::Data::Model::SynapseSignal::NEUTRAL_OUTCOMES
            raise ArgumentError, 'invalid task outcome' unless %i[success failed].include?(outcome) || (outcome.is_a?(Symbol) && neutral.include?(outcome.to_s))

            # Older hosts use task.failed for every non-completed status.
            # A nonterminal status or a conflicting receipt proves nothing.
            unless status.nil?
              actual = task_outcome(status: status)
              return { recorded: 0 } unless actual == outcome || (outcome == :failed && neutral.include?(actual.to_s))

              outcome = actual
            end
            log.debug { "record_outcome task_id=#{task_id} outcome=#{outcome} runner=#{runner_class} function=#{function}" }
            target = { task_id: task_id, target_runner_class: runner_class.to_s, target_function: function.to_s }
            claims = outcome == :failed ? Legion::Extensions::Synapse::Helpers::WorkflowReview.signals_awaiting_failure : Legion::Extensions::Synapse::Data::Model::SynapseSignal.unscored
            matches = claims.where(target).select(:id, :synapse_id, :task_id, :success_credit_pending, :evaluation_key, :target_runner_class, :target_function)
            recorded = matches.all.sum { |signal| apply_outcome(signal: signal.values, outcome: outcome) }
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if recorded.positive?
              log.info("record_outcome task_id=#{task_id} outcome=#{outcome} recorded=#{recorded} duration_ms=#{elapsed}")
            else
              log.debug { "record_outcome no matching unclaimed signals task_id=#{task_id} duration_ms=#{elapsed}" }
            end
            { recorded: recorded }
          end

          # Event delivery is process-local. Recover only a final destination
          # result whose persisted relationship, function and runner all match.
          def recover_outcomes(limit:, **)
            return { recorded: 0 } unless limit.positive? && available?

            tasks = Sequel[:tasks]
            signals = Sequel[:synapse_signals]
            routes = Sequel[:synapses]
            pending = recovery_pending(tasks: tasks, signals: signals, routes: routes)
            pending = exclude_stale_review_candidates(rows: pending, signals: signals)
            pending = pending.select(signals[:id], signals[:synapse_id], signals[:task_id], signals[:success_credit_pending],
                                     signals[:evaluation_key], signals[:target_runner_class], signals[:target_function],
                                     tasks[:status].as(:target_status)).order(signals[:id]).limit(limit).all
            recorded = pending.sum do |signal|
              apply_outcome(signal: signal.values, outcome: task_outcome(status: signal[:target_status]))
            end
            log.info("recover_outcomes recorded=#{recorded} matched=#{pending.size}") if recorded.positive?
            { recorded: recorded }
          end

          def install_events!(events:, **)
            @event_mutex.synchronize do
              return if @event_bus.equal?(events)

              @event_bus = events
              events.on('task.failed') { |event| record_outcome(**event, outcome: :failed) }
              events.on('task.completed') { |event| record_outcome(**event, outcome: :success) }
              events.on('task.skipped') { |event| record_outcome(**event, outcome: :skipped) }
              events.on('task.cancelled') { |event| record_outcome(**event, outcome: :cancelled) }
            end
          end

          private

          def recovery_pending(tasks:, signals:, routes:)
            Legion::Extensions::Synapse::Data::Model::SynapseSignal
              .join(:tasks, id: signals[:task_id])
              .join(:synapses, id: signals[:synapse_id])
              .join(:functions, id: tasks[:function_id])
              .join(:runners, id: Sequel[:functions][:runner_id])
              .where(recoverable_outcomes(tasks: tasks, signals: signals))
              .where(routes[:relationship_id] => tasks[:relationship_id], routes[:target_function_id] => tasks[:function_id],
                     signals[:target_runner_class] => Sequel[:runners][:namespace], signals[:target_function] => Sequel[:functions][:name])
          end

          def exclude_stale_review_candidates(rows:, signals:)
            review_window = settings[:workflow_review][:window_seconds]
            return rows unless review_window.is_a?(Integer) && review_window.positive?

            cutoff = Legion::Extensions::Synapse::Data::Model::SynapseSignal.instant(value: Time.now - review_window)
            rows.exclude(
              Sequel.&(
                { signals[:target_runner_class] => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET,
                  signals[:target_function]     => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_FUNCTION },
                Sequel[:synapse_signals][:created_at] < cutoff
              )
            )
          end

          def recoverable_outcomes(tasks:, signals:, **)
            statuses = Legion::Transport::Task::Protocol::STATUSES
            neutral = Legion::Extensions::Synapse::Data::Model::SynapseSignal::NEUTRAL_OUTCOMES
            scored = statuses.values_at(:completed, :failed, :exception)
            terminal = scored + statuses.values_at(*neutral.map(&:to_sym)).compact
            Sequel.|({ signals[:downstream_outcome] => nil, tasks[:status] => terminal },
                     { signals[:downstream_outcome] => neutral, tasks[:status] => scored },
                     { signals[:downstream_outcome] => 'unverified', tasks[:status] => statuses.values_at(:failed, :exception),
                      signals[:target_runner_class] => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET,
                      signals[:target_function] => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_FUNCTION })
          end

          def task_outcome(status:)
            kind = Legion::Transport::Task::Protocol::STATUSES.key(status)
            return :success if kind == :completed
            return :failed if %i[failed exception].include?(kind)

            kind if Legion::Extensions::Synapse::Data::Model::SynapseSignal::NEUTRAL_OUTCOMES.include?(kind.to_s)
          end

          def apply_outcome(signal:, outcome:)
            if Legion::Extensions::Synapse::Data::Model::SynapseSignal::NEUTRAL_OUTCOMES.include?(outcome.to_s)
              # Preserve eligibility for a later receipt, including legacy
              # observation mode, without crediting or penalizing this task.
              return Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(id: signal[:id], downstream_outcome: nil)
                                                                            .update(downstream_outcome: outcome.to_s)
            end

            if Legion::Extensions::Synapse::Helpers::TechnicalCanary.keyed?(key: signal[:evaluation_key])
              observed = Legion::Extensions::Synapse::Helpers::WorkflowReview.new.measured_outcome(signal: signal)
              return 0 unless observed && (observed == outcome || observed == :unverified)

              return record_outcome_once(signal: signal, outcome: observed)
            end
            if outcome == :success
              if signal[:target_runner_class] == Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET &&
                 signal[:target_function] == Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_FUNCTION
                outcome = Legion::Extensions::Synapse::Helpers::WorkflowReview.new.review_completion_outcome(signal: signal)
                return 0 unless outcome
              end
              return record_outcome_once(signal: signal, outcome: outcome)
            end
            return 0 unless outcome == :failed

            result = Legion::Extensions::Synapse::Client.new.handle_pain(
              synapse_id: signal[:synapse_id], task_id: signal[:task_id], signal_id: signal[:id]
            )
            result[:success] && !result[:duplicate] ? 1 : 0
          end

          def record_outcome_once(signal:, outcome:)
            # Only the outcome claim and its confidence credit are atomic; pain/revert
            # never run within an outer outcome transaction.
            model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
            model.db.transaction do
              changed = model.unscored.where(id: signal[:id]).update(
                downstream_outcome: outcome.to_s, success_credit_pending: false
              )
              if changed.positive? && signal[:success_credit_pending] && outcome != :unverified
                synapse = Legion::Extensions::Synapse::Data::Model::Synapse[signal[:synapse_id]]
                event = outcome == :success ? :success : :failure
                Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: event)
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
