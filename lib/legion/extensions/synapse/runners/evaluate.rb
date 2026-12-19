# frozen_string_literal: true

require_relative '../helpers/confidence'
require_relative '../helpers/proposals'
require_relative '../data/models/synapse'
require_relative '../data/models/synapse_mutation'
require_relative '../data/models/synapse_signal'
require_relative 'propose'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Evaluate
          include Propose

          def evaluate(synapse_id:, payload: {}, conditioner_client: nil, transformer_client: nil, **)
            Data::Model.define_synapse_model
            Data::Model.define_synapse_signal_model
            Data::Model.define_synapse_proposal_model
            synapse = Data::Model::Synapse[synapse_id]
            return { success: false, error: 'synapse not found' } unless synapse
            return { success: false, error: 'synapse not active' } unless Helpers::Confidence::EVALUABLE_STATUSES.include?(synapse.status)

            # Keep one mode through attention and transformation. A settings
            # reload must not elevate an observation while it is in flight.
            initial_confidence = synapse.confidence
            mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(initial_confidence)
            start_time = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond)

            # Step 1: Attention check
            attention_result = check_attention(synapse, payload, mode, conditioner_client)
            # Unavailable execution is not evidence for confidence or proposal learning.
            if attention_result[:unavailable]
              return {
                success: mode == :observe, mode: mode, passed: attention_result[:passed],
                transformed: false, result: payload, error: attention_result[:error],
                latency_ms: ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - start_time
              }
            end

            # Step 2: Transform (if attention passed and confidence allows)
            transform_result = if attention_result[:passed] && %i[transform autonomous].include?(mode)
                                 run_transform(synapse, payload, transformer_client)
                               else
                                 { success: attention_result[:passed], result: payload }
                               end

            elapsed = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :millisecond) - start_time
            if transform_result[:unavailable]
              return {
                success: false, mode: mode, passed: attention_result[:passed],
                transformed: false, result: payload, error: transform_result[:error], latency_ms: elapsed
              }
            end

            # Step 3: Record signal
            signal_record = record_signal(synapse, attention_result[:observed_passed], transform_result[:success], elapsed,
                                          success_credit_pending: mode == :observe && transform_result[:success])

            # Step 4: Observation and correct filtering are neutral; transform failures are penalized once.
            new_confidence = adjust_evaluation_confidence(synapse: synapse, transform_result: transform_result,
                                                          mode: mode, attention_result: attention_result)

            # Step 5: Generate proposals if autonomous
            promoted = new_confidence > initial_confidence && Legion::Extensions::Synapse::Helpers::Confidence.can_self_modify?(new_confidence)
            if (mode == :autonomous || promoted) && Legion::Extensions::Synapse::Helpers::Proposals.reactive?
              propose_reactive(
                synapse: synapse, payload: payload, signal_id: signal_record&.id,
                attention_result: attention_result, transform_result: transform_result,
                transformer_client: transformer_client
              )
            end

            {
              success:     transform_result[:success],
              mode:        mode,
              passed:      attention_result[:passed],
              transformed: transform_result[:transformed] == true,
              result:      transform_result[:result],
              latency_ms:  elapsed,
              signal_id:   signal_record.id
            }
          end

          private

          def adjust_evaluation_confidence(synapse:, transform_result:, mode:, attention_result:)
            return synapse.confidence if mode == :observe || !attention_result[:passed]
            return synapse.confidence if transform_result[:validation_failure]

            event = transform_result[:success] ? :success : :failure
            Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: event)
          end

          def check_attention(synapse, payload, mode, conditioner_client)
            return { passed: true, observed_passed: true } if synapse.attention.nil? || synapse.attention.empty?
            return { passed: mode == :observe, unavailable: true, error: 'conditioner unavailable' } unless conditioner_client.respond_to?(:evaluate)

            result = conditioner_client.evaluate(conditions: Legion::JSON.load(synapse.attention), values: payload)
            # Preserve the measured verdict even when observe mode permits pass-through.
            { passed: mode == :observe || result[:valid], observed_passed: result[:valid] }
          end

          def run_transform(synapse, payload, transformer_client)
            return { success: true, result: payload } if synapse.transform.nil? || synapse.transform.empty?
            return { success: false, result: payload, unavailable: true, error: 'transformer unavailable' } unless transformer_client.respond_to?(:transform)

            transform_def = Legion::JSON.load(synapse.transform)
            result = transformer_client.transform(
              transformation: transform_def[:template] || transform_def[:transformation],
              payload:        payload,
              engine:         transform_def[:engine]&.to_sym,
              schema:         transform_def[:schema]
            )

            if result[:success]
              { success: true, transformed: true, result: result[:result] }
            else
              Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: :validation_failure)
              { success: false, result: payload, error: result[:errors], validation_failure: true }
            end
          end

          def record_signal(synapse, passed_attention, transform_success, latency_ms, success_credit_pending: false)
            Data::Model::SynapseSignal.create(
              synapse_id:             synapse.id,
              passed_attention:       passed_attention,
              transform_success:      transform_success,
              latency_ms:             latency_ms.to_i,
              success_credit_pending: success_credit_pending
            )
          end

          include Legion::Extensions::Helpers::Lex if defined?(Legion::Extensions::Helpers::Lex)
        end
      end
    end
  end
end
