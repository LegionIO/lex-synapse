# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/runners/propose'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Evaluate
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Runners::Propose

          def evaluate(synapse_id:, payload: {}, conditioner_client: nil, transformer_client: nil, **)
            synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end
            unless Legion::Extensions::Synapse::Helpers::Confidence::EVALUABLE_STATUSES.include?(synapse.status)
              log.debug { "evaluate blocked synapse_id=#{synapse_id} status=#{synapse.status}" }
              return { success: false, error: 'synapse not active' }
            end

            # Keep one mode through attention and transformation. A settings
            # reload must not elevate an observation while it is in flight.
            initial_confidence = synapse.confidence
            mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: initial_confidence)
            promotion_threshold = settings[:confidence][:autonomy_thresholds][:autonomous]
            start_time = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)

            log.debug { "evaluate synapse_id=#{synapse.id} confidence=#{initial_confidence} mode=#{mode}" }
            # Step 1: Attention check
            attention_result = check_attention(synapse, payload, mode, conditioner_client)
            # Unavailable execution is not evidence for confidence or proposal learning.
            log.debug { "evaluate attention measured=#{attention_result[:observed_passed]} passed=#{attention_result[:passed]}" }
            if attention_result[:unavailable]
              return unavailable_result(mode: mode, payload: payload, passed: attention_result[:passed], error: attention_result[:error],
                                        start_time: start_time)
            end

            # Step 2: Transform (if attention passed and confidence allows)
            transform_result = if attention_result[:passed] && %i[transform autonomous].include?(mode)
                                 run_transform(synapse, payload, transformer_client)
                               else
                                 { success: attention_result[:passed], result: payload }
                               end

            if transform_result[:unavailable]
              return unavailable_result(mode: mode, payload: payload, passed: attention_result[:passed], error: transform_result[:error],
                                        start_time: start_time)
            end

            # Step 3: Record signal
            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - start_time
            signal_record = record_signal(synapse, attention_result[:observed_passed], transform_result[:success], elapsed,
                                          success_credit_pending: mode == :observe && transform_result[:success])

            # Step 4: Observation and correct filtering are neutral; transform failures are penalized once.
            new_confidence = adjust_evaluation_confidence(synapse: synapse, transform_result: transform_result,
                                                          mode: mode, attention_result: attention_result)

            # Step 5: Generate proposals if autonomous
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

          def adjust_evaluation_confidence(synapse:, transform_result:, mode:, attention_result:)
            return synapse.confidence if mode == :observe || !attention_result[:passed]
            return synapse.confidence if transform_result[:validation_failure]

            event = transform_result[:success] ? :success : :failure
            Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: event)
          end

          def check_attention(synapse, payload, mode, conditioner_client)
            return { passed: true, observed_passed: true } if synapse.attention.nil? || synapse.attention.empty?
            return { passed: mode == :observe, unavailable: true, error: 'conditioner unavailable' } unless conditioner_client

            result = conditioner_client.evaluate(conditions: Legion::JSON.load(synapse.attention), values: payload)
            # Preserve the measured verdict even when observe mode permits pass-through.
            { passed: mode == :observe || result[:valid], observed_passed: result[:valid] }
          end

          def run_transform(synapse, payload, transformer_client)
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
              payload:        payload,
              engine:         engine,
              schema:         transform_def[:schema]
            )

            if result[:success]
              { success: true, transformed: true, result: result[:result] }
            else
              log.warn("evaluate rejected transform synapse_id=#{synapse.id} reason=validation_failed")
              Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: :validation_failure)
              { success: false, result: payload, error: result[:errors], validation_failure: true }
            end
          end

          def record_signal(synapse, passed_attention, transform_success, latency_ms, success_credit_pending: false)
            Legion::Data::Model::Synapse::SynapseSignal.create(
              synapse_id:             synapse.id,
              passed_attention:       passed_attention,
              transform_success:      transform_success,
              latency_ms:             latency_ms.to_i,
              success_credit_pending: success_credit_pending
            )
          end
        end
      end
    end
  end
end
