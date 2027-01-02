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
            return { wrapped: false } unless synapse.values[:observation_binding].nil?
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
            input = relationship_input(payload: payload, original_args: original_args, evaluation_key: evaluation_key)
            evaluation = client.evaluate(synapse_id: synapse.id, payload: payload, relationship_input: input, evaluation_key: evaluation_key)
            allowed = evaluation[:success] == true && evaluation[:passed] == true
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("evaluate_relationship relationship_id=#{relationship_id} synapse_id=#{synapse.id} allowed=#{allowed} duration_ms=#{elapsed}")
            evaluation.merge(wrapped: true, allowed: allowed)
          end

          # Read committed native task evidence. Never allocate an execution
          # claim, publish work or return an execution token.
          def observation(task_id:, attempt_id: nil, execution_token: nil, **)
            return unless task_id.is_a?(Integer) && task_id.positive? && available?

            records = observation_records(task_id: task_id)
            return unless records

            payload = observation_inputs(records: records, attempt_id: attempt_id, execution_token: execution_token)
            return unless payload

            observation_projection(records: records, payload: payload)
          rescue Legion::JSON::ParseError, Sequel::DatabaseError => e
            handle_exception(e, level: :warn, operation: :read_observation_task, task_id: task_id)
            nil
          end

          # The native task is already executing or committed. This records
          # one observation; it never grants execution or changes delivery.
          def record_observation!(task_id:, runner_class:, function:, outcome: nil, **context)
            return { recorded: false, reason: :invalid_id } unless task_id.is_a?(Integer) && task_id.positive?
            return { recorded: false, reason: :unavailable } unless available?

            model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
            existing = model.where(task_id: task_id).limit(2).all
            unless existing.empty?
              return { recorded: false, reason: existing.any? { |row| row[:evaluation_key].nil? } ? :legacy_observation_exists : :observation_exists,
                       signal_id: existing.one? ? existing.first.id : nil }
            end
            evidence = observation(task_id: task_id, **context.slice(:attempt_id, :execution_token))
            return { recorded: false, reason: :unverified_observation } unless evidence
            return { recorded: false, reason: :target_mismatch } unless evidence.values_at(:runner_class, :function) == [runner_class.to_s, function.to_s]
            return { recorded: false, reason: :uncommitted_outcome } if outcome && task_outcome(status: evidence[:status]) != outcome
            return { recorded: false, reason: :unverified_observation } unless observation_admitted?(evidence: evidence)
            return { recorded: false, reason: :observation_exists } if model.where(task_id: task_id).any?

            decision = { mode: 'observe', passed: true, transformed: false, task_key: evidence[:task_key],
                         result_digest: evidence[:result_digest], attempt_id: evidence[:attempt_id] }
            signal = model.create(synapse_id: evidence[:synapse_id], evaluation_key: evidence[:evaluation_key], task_id: task_id,
                                  target_runner_class: evidence[:runner_class], target_function: evidence[:function],
                                  created_at: model.instant(value: Time.now), passed_attention: true, transform_success: true,
                                  success_credit_pending: true, evaluation_result: Legion::JSON.dump(decision))
            { recorded: true, signal_id: signal.id, task_id: task_id }
          rescue Sequel::UniqueConstraintViolation => e
            handle_exception(e, level: :warn, operation: :claim_observation, task_id: task_id)
            { recorded: false, reason: :observation_exists }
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

          def record_outcome(task_id:, outcome:, runner_class:, function:, status: nil, **context)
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
            if %i[success failed].include?(outcome)
              record_observation!(task_id: task_id, runner_class: runner_class, function: function, outcome: outcome,
                                  **context.slice(:attempt_id, :execution_token))
            end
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
            recorded += recover_missing_observations(limit: limit - pending.size) if pending.size < limit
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

          def observation_records(task_id:)
            required = %w[task relationship chain function runner extension]
            return unless (required - Array(Legion::Data::Models.loaded_models)).empty?

            task = Legion::Data::Model::Task[task_id]
            return unless observable_task?(task: task)

            routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: task[:relationship_id]).limit(2).all
            return unless routes.one?

            route = routes.first
            wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper
            binding = wrapper.observation_binding(synapse: route.values)
            return unless binding && wrapper.status(relationship_id: route[:relationship_id])[:success]

            parent = Legion::Data::Model::Task[task[:parent_id]]
            return unless observation_parent?(task: task, parent: parent, route: route, binding: binding)

            target = observation_target(task: task)
            return unless target

            target.merge(task: task, parent: parent, route: route, binding: binding)
          end

          def observable_task?(task:)
            task && %w[task.running task.completed task.failed task.exception].include?(task[:status]) &&
              task[:parent_id] && task[:relationship_id] && task[:cancelled_at].nil?
          end

          def observation_parent?(task:, parent:, route:, binding:)
            return false unless parent && parent.id > binding[:after_task_id]

            expected = { status: 'task.completed', cancelled_at: nil, function_id: route[:source_function_id], tenant_id: task[:tenant_id] }
            return false unless parent.values.slice(*expected.keys) == expected
            return false unless task[:function_id] == route[:target_function_id] && task[:master_id] == (parent[:master_id] || parent.id)
            return false unless task[:tenant_id] == Legion::Settings.dig(:data, :tenant_id)

            [task.class.db, parent.class.db, route.class.db].all? { |db| db.equal?(Legion::Data::Model::Relationship.db) }
          end

          def observation_target(task:)
            target = Legion::Data::Model::Function[task[:function_id]]
            runner = target && Legion::Data::Model::Runner[target[:runner_id]]
            edge = Legion::Data::Model::Relationship[task[:relationship_id]]
            { target: target, runner: runner, edge: edge } if target && runner && edge
          end

          def observation_inputs(records:, attempt_id:, execution_token:)
            payload = observation_payload(task: records[:task])
            original = observation_payload(task: records[:parent])
            return unless payload && original
            return unless observation_claim?(payload: payload, attempt_id: attempt_id,
                                             execution_token: execution_token) && observation_claim?(payload: original)
            return unless observation_entries?(entry: payload[:entry_binding], original: original[:entry_binding], records: records)

            payload
          end

          def observation_entries?(entry:, original:, records:)
            fields = %i[chain_id chain_name root_function_id scope_kind scope_ref tenant_id graph_revision]
            return false unless entry.is_a?(Hash) && entry == original && fields.all? { |field| entry.key?(field) }
            return false unless entry[:chain_id] == records[:binding][:chain_id] && entry[:tenant_id] == records[:task][:tenant_id]
            return false unless entry[:root_function_id].is_a?(Integer) && entry[:root_function_id].positive?

            chain = Legion::Data::Model::Chain[entry[:chain_id]]
            chain && entry[:chain_name] == chain[:name] && entry[:graph_revision].is_a?(String) && !entry[:graph_revision].empty?
          end

          def observation_projection(records:, payload:)
            task, parent, route = records.values_at(:task, :parent, :route)
            return unless observation_arguments?(task: task, payload: payload, function: records[:target], runner: records[:runner])
            return unless parent[:results].is_a?(String)

            result = Legion::JSON.load(parent[:results])
            key = observation_key(task: task, parent: parent, payload: payload, edge: records[:edge], result: result, route: route)
            return unless key

            evaluation_key = if Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: route.values)
                               Legion::Extensions::Synapse::Helpers::TechnicalCanary.evaluation_key(synapse: route.values, task_key: key, payload: result)
                             else
                               key
                             end
            return unless evaluation_key

            { task_id: task.id, parent_id: parent.id, master_id: task[:master_id], tenant_id: task[:tenant_id],
              synapse_id: route.id, relationship_id: records[:edge].id, chain_id: records[:binding][:chain_id], status: task[:status],
              source_function_id: parent[:function_id], target_function_id: task[:function_id], runner_class: records[:runner][:namespace],
              function: records[:target][:name], attempt_id: payload[:execution][:attempt_id], task_key: key, evaluation_key: evaluation_key,
              result_digest: Legion::Extensions::Synapse::Data::Model::SynapseSignal.result_digest(payload: result) }
          end

          def retained_observation_key(payload:, prefix:)
            index, retained = payload.values_at(:child_index, :execution_key)
            return false if !index.nil? && (!index.is_a?(Integer) || index.negative?)

            return false if retained && !(retained.is_a?(String) && retained.start_with?(prefix) && retained.delete_prefix(prefix).match?(/\A\d+\z/))
            return retained if index.nil?

            key = "#{prefix}#{index}"
            retained && retained != key ? false : key
          end

          def single_observation?(payload:, edge:, result:, route:)
            wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper
            return true if wrapper.review_route?(synapse: route.values) || Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: route.values)

            value = result.is_a?(Array) && result.one? ? result.first : result
            edge[:transformation].nil? && edge[:engine].nil? &&
              (result.is_a?(Hash) || (result.is_a?(Array) && result.one?)) && payload[:options][:args] == value
          end

          def current_observation?(signal:, outcome:)
            route = Legion::Extensions::Synapse::Data::Model::Synapse[signal[:synapse_id]]
            if route && !route.values[:observation_binding].nil?
              return false unless Legion::Extensions::Synapse::Helpers::RelationshipWrapper.observation_binding(synapse: route.values)

              task = Legion::Data::Model::Task[signal[:task_id]]
              return false unless task && task_outcome(status: task[:status]) == outcome

              saved = Legion::Extensions::Synapse::Data::Model::SynapseSignal[signal[:id]]
              claim = saved && saved[:evaluation_result].is_a?(String) && Legion::JSON.load(saved[:evaluation_result])
              if claim.is_a?(Hash) && claim[:attempt_id]
                evidence = observation(task_id: signal[:task_id], attempt_id: claim[:attempt_id])
                return false unless evidence && evidence[:evaluation_key] == signal[:evaluation_key]
              end
            end
            true
          end

          def relationship_input(payload:, original_args:, evaluation_key:)
            fields = { results: payload, args: payload, function_args: original_args || {} }
            # Before Tasker sent original_args, callers could already supply
            # these three fields themselves. Preserve their prepared envelope.
            if !payload.is_a?(Hash)
              fields
            elsif original_args.nil? && evaluation_key.nil?
              fields.merge(payload)
            else
              payload.merge(fields)
            end
          end

          def observation_payload(task:)
            return unless task[:payload].is_a?(String)

            payload = Legion::JSON.load(task[:payload])
            payload if payload.is_a?(Hash)
          end

          def observation_claim?(payload:, attempt_id: nil, execution_token: nil)
            claim = payload[:execution]
            return false unless claim.is_a?(Hash)
            return false unless %i[attempt_id execution_token].all? { |field| claim[field].is_a?(String) && !claim[field].strip.empty? }
            return false if attempt_id && attempt_id != claim[:attempt_id]
            return false if execution_token && execution_token != claim[:execution_token]

            true
          end

          def observation_arguments?(task:, payload:, function:, runner:)
            options = payload[:options]
            return false unless options.is_a?(Hash) && options[:args].is_a?(Hash) && task[:function_args].is_a?(String)
            return false unless Legion::JSON.load(task[:function_args]) == options[:args]

            expected = { function_id: task[:function_id], relationship_id: task[:relationship_id], runner_class: runner[:namespace], function: function[:name],
                         parent_id: task[:parent_id], master_id: task[:master_id], chain_id: payload[:entry_binding][:chain_id] }
            actual = options.slice(*expected.keys).merge(runner_class: options[:runner_class].to_s, function: options[:function].to_s)
            return false unless actual == expected

            optional = { task_id: task.id, attempt_id: payload[:execution][:attempt_id], execution_token: payload[:execution][:execution_token] }
            optional.all? { |field, value| !options.key?(field) || options[field] == value }
          end

          def observation_key(task:, parent:, payload:, edge:, result:, route:)
            prefix = "task:#{parent.id}:relationship:#{edge.id}:child:"
            retained = retained_observation_key(payload: payload, prefix: prefix)
            return if retained == false

            key = retained
            key ||= "#{prefix}0" if single_observation?(payload: payload, edge: edge, result: result, route: route)
            return unless key

            stored = task.values[:idempotency_key]
            key if stored.is_a?(String) && Legion::Data::Model::Task.idempotency_key_for(key) == stored
          end

          def observation_admitted?(evidence:)
            wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper
            if evidence.values_at(:runner_class, :function) == [wrapper::REVIEW_TARGET, wrapper::REVIEW_FUNCTION]
              route = Legion::Extensions::Synapse::Data::Model::Synapse[evidence[:synapse_id]]
              return false unless route

              return Legion::Extensions::Synapse::Helpers::WorkflowReview.new.ready?(
                synapse: route.values, payload: { status: 'ready' }, review_task: evidence, evaluation_key: evidence[:evaluation_key]
              )
            end
            if evidence[:runner_class] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::TARGET
              task = Legion::Data::Model::Task[evidence[:task_id]]
              parent = Legion::Data::Model::Task[evidence[:parent_id]]
              return false unless task && parent && task[:function_args].is_a?(String) && parent[:results].is_a?(String)

              return Legion::JSON.load(task[:function_args]) == Legion::JSON.load(parent[:results])
            end
            true
          end

          def recover_missing_observations(limit:)
            required = %w[task relationship chain function runner extension]
            return 0 unless (required - Array(Legion::Data::Models.loaded_models)).empty?
            return 0 unless Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:observation_binding)

            tasks = Sequel[:tasks]
            routes = Sequel[:synapses]
            functions = Sequel[:functions]
            runners = Sequel[:runners]
            signals = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(task_id: tasks[:id]).select(1)
            rows = Legion::Data::Model::Task.join(:synapses, relationship_id: tasks[:relationship_id])
                                            .join(:functions, id: tasks[:function_id]).join(:runners, id: functions[:runner_id])
                                            .where(tasks[:status] => %w[task.completed task.failed task.exception], tasks[:cancelled_at] => nil)
                                            .exclude(tasks[:parent_id] => nil).exclude(routes[:observation_binding] => nil).exclude(signals.exists)
                                            .select(tasks[:id], tasks[:status], runners[:namespace].as(:runner_class), functions[:name].as(:function))
            missing_observation_candidates(rows: rows, limit: limit).sum do |row|
              record_outcome(task_id: row[:id], status: row[:status], outcome: task_outcome(status: row[:status]),
                             runner_class: row[:runner_class], function: row[:function])[:recorded]
            end
          end

          def missing_observation_candidates(rows:, limit:)
            model = Legion::Data::Model::Task
            scan = Thread.current.thread_variable_get(:legion_synapse_observation_scan)
            scan = reset_observation_scan(model: model) unless scan && scan[:db].equal?(model.db)
            candidates = observation_scan_rows(rows: rows, limit: limit, scan: scan)
            if candidates.empty?
              scan = reset_observation_scan(model: model)
              candidates = observation_scan_rows(rows: rows, limit: limit, scan: scan)
            end
            scan[:after] = candidates.last[:id] unless candidates.empty?
            candidates
          end

          def reset_observation_scan(model:)
            scan = { db: model.db, after: 0, through: model.max(:id) || 0 }
            Thread.current.thread_variable_set(:legion_synapse_observation_scan, scan)
          end

          def observation_scan_rows(rows:, limit:, scan:)
            id = Sequel[:tasks][:id]
            rows.where(id > scan[:after]).where(id <= scan[:through])
                .distinct.order(id).limit(limit).naked.all
          end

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
            return 0 unless current_observation?(signal: signal, outcome: outcome)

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
              overlap = model.observation_overlap?(synapse_id: signal[:synapse_id], task_id: signal[:task_id], signal_id: signal[:id])
              changed = model.unscored.where(id: signal[:id]).update(
                downstream_outcome: outcome.to_s, success_credit_pending: false
              )
              if changed.positive? && overlap
                log.warn("observation outcome unassessed signal_id=#{signal[:id]} task_id=#{signal[:task_id]} reason=legacy_overlap")
              end
              if changed.positive? && signal[:success_credit_pending] && outcome != :unverified && !overlap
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
