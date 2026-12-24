# frozen_string_literal: true

require 'digest/sha2'
require 'legion/logging/helper'

require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/helpers/technical_canary'
require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/runners/propose'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Evaluate
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Runners::Propose

          def evaluate(synapse_id:, payload: {}, conditioner_client: nil, transformer_client: nil, **context)
            observed_at = Time.now
            synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end
            unless Legion::Extensions::Synapse::Helpers::Confidence::EVALUABLE_STATUSES.include?(synapse.status)
              log.debug { "evaluate blocked synapse_id=#{synapse_id} status=#{synapse.status}" }
              return { success: false, error: 'synapse not active' }
            end

            identity = evaluation_identity(synapse: synapse, context: context, payload: payload)
            return { success: false, passed: false, reason: :unverified_event } unless identity

            previous = existing_signal(synapse_id: synapse.id, key: identity[:key])
            return recorded_decision(signal: previous, payload: payload, task_key: identity[:task_key]) if previous

            # Keep one mode through attention and transformation. A settings
            # reload must not elevate an observation while it is in flight.
            initial_confidence = synapse.confidence
            mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: initial_confidence)
            promotion_threshold = settings[:confidence][:autonomy_thresholds][:autonomous]
            start_time = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)

            log.debug { "evaluate synapse_id=#{synapse.id} confidence=#{initial_confidence} mode=#{mode}" }
            input = context.fetch(:relationship_input, payload)
            attention_result = check_attention(synapse, input, mode, conditioner_client)
            # Unavailable execution is not evidence for confidence or proposal learning.
            log.debug { "evaluate attention measured=#{attention_result[:observed_passed]} passed=#{attention_result[:passed]}" }
            transform_result = if attention_result[:unavailable]
                                 attention_result
                               elsif attention_result[:passed] && %i[transform autonomous].include?(mode)
                                 run_transform(synapse, payload, transformer_client, input: input)
                               else
                                 { success: attention_result[:passed], result: payload }
                               end

            if transform_result[:unavailable]
              return unavailable_result(mode: mode, payload: payload, passed: attention_result[:passed], error: transform_result[:error],
                                        start_time: start_time)
            end

            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - start_time
            signal_record, new_confidence = record_evaluation(
              synapse: synapse, identity: identity, mode: mode, payload: payload, observed_at: observed_at, elapsed: elapsed,
              attention: attention_result, transform: transform_result
            )
            return recorded_decision(signal: signal_record, payload: payload, task_key: identity[:task_key]) unless new_confidence

            promoted = new_confidence > initial_confidence && new_confidence >= promotion_threshold &&
                       Legion::Extensions::Synapse::Helpers::Confidence.can_self_modify?(confidence: new_confidence)
            if (mode == :autonomous || promoted) && Legion::Extensions::Synapse::Helpers::Proposals.reactive?
              propose_reactive(
                synapse: synapse, payload: payload, signal_id: signal_record.id,
                attention_result: attention_result, transform_result: transform_result,
                transformer_client: transformer_client
              )
            end

            evaluated_result(synapse_id: synapse.id, signal_id: signal_record.id, mode: mode, passed: attention_result[:passed],
                             transform: transform_result, elapsed: elapsed, start_time: start_time)
          end

          private

          def evaluated_result(synapse_id:, signal_id:, mode:, passed:, transform:, elapsed:, start_time:)
            duration = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - start_time
            log.info("evaluate synapse_id=#{synapse_id} signal_id=#{signal_id} mode=#{mode} passed=#{passed} " \
                     "transformed=#{transform[:transformed] == true} success=#{transform[:success]} duration_ms=#{duration}")
            {
              success:     transform[:success],
              mode:        mode,
              passed:      passed,
              transformed: transform[:transformed] == true,
              result:      transform[:result],
              latency_ms:  elapsed,
              signal_id:   signal_id
            }
          end

          def unavailable_result(mode:, payload:, passed:, error:, start_time:)
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - start_time
            log.warn("evaluate unavailable mode=#{mode} reason=#{error} passed=#{passed} duration_ms=#{elapsed}")
            {
              success: mode == :observe, mode: mode, passed: passed, transformed: false,
              result: payload, error: error, latency_ms: elapsed
            }
          end

          def adjust_evaluation_confidence(synapse:, transform_result:, pending:, attention_result:)
            return synapse.confidence if pending || !attention_result[:passed]

            event = transform_result[:success] ? :success : :validation_failure
            Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: event)
          end

          def check_attention(synapse, payload, mode, conditioner_client)
            return { passed: true, observed_passed: true } if synapse.attention.nil? || synapse.attention.empty?
            return { passed: mode == :observe, unavailable: true, error: 'conditioner unavailable' } unless conditioner_client

            result = conditioner_client.evaluate(conditions: Legion::JSON.load(synapse.attention), values: payload)
            # Preserve the measured verdict even when observe mode permits pass-through.
            { passed: mode == :observe || result[:valid], observed_passed: result[:valid] }
          end

          def run_transform(synapse, payload, transformer_client, input:)
            return { success: true, result: payload } if synapse.transform.nil? || synapse.transform.empty?
            return { success: false, result: payload, unavailable: true, error: 'transformer unavailable' } unless transformer_client

            transform_def = Legion::JSON.load(synapse.transform)
            template = transform_def[:template] || transform_def[:transformation]
            engine = transform_def[:engine]&.to_sym
            if engine == :llm
              size = " input_bytes=#{template.bytesize}" if template.is_a?(String)
              fields = " payload_fields=#{payload.size}" if payload.is_a?(Hash)
              log.unknown("action=gaia_llm_call source=lex-synapse operation=run_transform api=transform#{size} synapse_id=#{synapse.id}#{fields}")
            end
            result = transformer_client.transform(
              transformation: template,
              payload:        input,
              engine:         engine,
              schema:         transform_def[:schema]
            )

            if result[:success]
              { success: true, transformed: true, result: result[:result] }
            else
              log.warn("evaluate rejected transform synapse_id=#{synapse.id} reason=validation_failed")
              { success: false, result: payload, error: result[:errors] }
            end
          end

          def evaluation_identity(synapse:, context:, payload:)
            key = context[:evaluation_key] if context.key?(:relationship_input)
            return { key: key } unless Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: synapse)
            return if settings[:enabled] == false

            event = Legion::Extensions::Synapse::Helpers::TechnicalCanary.evaluation_key(synapse: synapse, task_key: key, payload: payload)
            { key: event, task_key: key } if event
          end

          def existing_signal(synapse_id:, key:)
            return if key.nil?
            raise ArgumentError, 'evaluation_key must be a nonempty string' unless key.is_a?(String) && !key.strip.empty?

            Legion::Data::Model::Synapse::SynapseSignal.first(synapse_id: synapse_id, evaluation_key: key)
          end

          def record_evaluation(synapse:, identity:, mode:, payload:, observed_at:, elapsed:, attention:, transform:)
            key = identity[:key]
            pending = transform[:success] && (mode == :observe || !key.nil?)
            model = Legion::Data::Model::Synapse::SynapseSignal
            fields = { synapse_id: synapse.id, created_at: model.instant(value: observed_at), passed_attention: attention[:observed_passed],
                       transform_success: transform[:success], latency_ms: elapsed, success_credit_pending: pending }
            if key
              decision = { mode: mode, passed: attention[:passed], transformed: transform[:transformed] == true }
              decision[:task_key] = identity[:task_key] if identity[:task_key]
              if decision[:transformed] && transform[:result] != payload
                decision[:result] = transform[:result]
              elsif transform[:success]
                decision[:result_digest] = Digest::SHA256.hexdigest(Legion::JSON.dump(ordered_result(value: payload)))
              end
              fields[:evaluation_key] = key
              fields[:evaluation_result] = Legion::JSON.dump(decision)
            end

            # Only the winning signal earns an adjustment. External work stays
            # outside this transaction, including any subsequent model review.
            options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
            model.db.transaction(savepoint: true, retry_on: Sequel::UniqueConstraintViolation, **options) do
              prior = existing_signal(synapse_id: synapse.id, key: key)
              next [prior, nil] if prior

              signal = model.create(fields)
              score = adjust_evaluation_confidence(synapse: synapse, transform_result: transform, pending: pending, attention_result: attention)
              [signal, score]
            end
          end

          def recorded_decision(signal:, payload:, task_key:)
            decision = Legion::JSON.load(signal.evaluation_result)
            return { success: false, passed: false, reason: :duplicate_event } unless decision[:task_key] == task_key

            if decision[:result_digest] && decision[:result_digest] != Digest::SHA256.hexdigest(Legion::JSON.dump(ordered_result(value: payload)))
              # A collector replay must never reuse a different result or
              # create a replacement signal, even across JSON upgrades.
              return { success: false, passed: false, reason: :unverified_event } if task_key

              raise ArgumentError, 'the accepted evaluation key belongs to a different result'
            end

            log.debug { "evaluate replay synapse_id=#{signal.synapse_id} signal_id=#{signal.id} passed=#{decision[:passed]}" }
            { signal_id: signal.id, success: signal.transform_success, latency_ms: signal.latency_ms,
              passed: decision.fetch(:passed), mode: decision.fetch(:mode).to_sym,
              transformed: decision.fetch(:transformed), result: decision.fetch(:result, payload) }
          end

          # The standalone client has no host task model. Preserve the same
          # order for object fields after a transport JSON round trip.
          def ordered_result(value:)
            case value
            when Hash then value.sort_by { |key, _| key.to_s }.to_h { |key, field| [key, ordered_result(value: field)] }
            when Array then value.map { |field| ordered_result(value: field) }
            else value
            end
          end
        end
      end
    end
  end
end
