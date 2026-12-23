# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/synapse/helpers/target_schema'

require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/data'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Propose
          include Legion::Settings::Helper
          include Legion::Logging::Helper

          def propose_reactive(synapse:, payload:, signal_id:, attention_result:, transform_result:,
                               transformer_client: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            unless Legion::Extensions::Synapse::Helpers::Proposals.reactive?
              log.debug('propose_reactive skipped reason=disabled')
              return { proposals: [] }
            end
            unless transformer_client
              log.warn("propose_reactive skipped reason=transformer_unavailable signal_id=#{signal_id}")
              return { proposals: [] }
            end

            log.debug { "propose_reactive synapse_id=#{synapse.id} signal_id=#{signal_id} transform_success=#{transform_result[:success]}" }
            proposals = []

            # Trigger 1: No transform template exists
            proposals << propose_llm_transform(synapse, payload, signal_id, transformer_client) if synapse.transform.nil? || synapse.transform.to_s.strip.empty?

            # Trigger 2: Transform failed
            if transform_result[:success] == false && synapse.transform && !synapse.transform.to_s.strip.empty?
              proposals << propose_transform_fix(synapse, payload, signal_id, transform_result, transformer_client)
            end

            # Trigger 3: Pain correlation — attention passed but recent downstream failures
            proposals << propose_attention_adjustment(synapse, payload, signal_id, transformer_client) if attention_result[:passed]

            results = proposals.compact
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("propose_reactive synapse_id=#{synapse.id} proposals=#{results.size} duration_ms=#{elapsed}")
            { proposals: results }
          end

          def propose_proactive(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            unless Legion::Extensions::Synapse::Helpers::Proposals.proactive?
              log.debug('propose_proactive skipped reason=disabled')
              return { proposals: [] }
            end

            max_per_run = settings[:proposals][:max_per_run]
            log.debug { "propose_proactive limit=#{max_per_run}" }
            return { proposals: [] } unless max_per_run.positive?

            all_proposals = []

            Legion::Data::Model::Synapse::Synapse.where(status: 'active').all.each do |synapse|
              next unless Legion::Extensions::Synapse::Helpers::Confidence.can_self_modify?(confidence: synapse.confidence)

              count = 0
              proposal = analyze_success_rate(synapse)
              if proposal
                all_proposals << proposal
                count += 1
              end

              if count < max_per_run
                proposal = analyze_payload_drift(synapse)
                if proposal
                  all_proposals << proposal
                  count += 1
                end
              end

              if count < max_per_run
                proposal = analyze_routing(synapse)
                all_proposals << proposal if proposal
              end
            end

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if all_proposals.empty?
              log.debug { "propose_proactive no candidates duration_ms=#{elapsed}" }
            else
              log.info("propose_proactive proposals=#{all_proposals.size} duration_ms=#{elapsed}")
            end
            { proposals: all_proposals }
          end

          private

          def propose_llm_transform(synapse, payload, signal_id, transformer_client)
            source_schema = infer_schema(payload)
            target_schema = lookup_target_schema(synapse)
            prompt = build_transform_prompt(source_schema, target_schema)

            llm_result = call_llm(transformer_client: transformer_client, prompt: prompt, operation: __method__, synapse_id: synapse.id)
            create_proposal(
              synapse: synapse, signal_id: signal_id, proposal_type: 'llm_transform',
              trigger: 'reactive',
              inputs: Legion::JSON.dump({ source_schema: source_schema, target_schema: target_schema }),
              output: llm_result[:output],
              rationale: 'no transform template exists for this synapse'
            )
          end

          def propose_transform_fix(synapse, payload, signal_id, transform_result, transformer_client)
            source_schema = infer_schema(payload)
            current_transform = synapse.transform
            errors = transform_result[:error]
            prompt = build_fix_prompt(current_transform, source_schema, errors)

            llm_result = call_llm(transformer_client: transformer_client, prompt: prompt, operation: __method__, synapse_id: synapse.id)
            create_proposal(
              synapse: synapse, signal_id: signal_id, proposal_type: 'transform_mutation',
              trigger: 'reactive',
              inputs: Legion::JSON.dump({ current_transform: current_transform, errors: errors, payload_schema: source_schema }),
              output: llm_result[:output],
              rationale: "transform failed: #{Array(errors).first}"
            )
          end

          def propose_attention_adjustment(synapse, payload, signal_id, transformer_client)
            threshold = settings[:proposals][:pain_correlation_threshold]
            return unless threshold.positive?

            context_limit = settings[:proposals][:failure_context_limit]
            failures = Legion::Data::Model::Synapse::SynapseSignal.where(synapse_id: synapse.id, downstream_outcome: 'failed')
                                                                  .order(Sequel.desc(:id)).limit([threshold, context_limit].max).count
            return if failures < threshold

            recent_failures = [failures, context_limit].min
            prompt = build_attention_prompt(synapse.attention, payload, recent_failures)

            llm_result = call_llm(transformer_client: transformer_client, prompt: prompt, operation: __method__, synapse_id: synapse.id)
            create_proposal(
              synapse: synapse, signal_id: signal_id, proposal_type: 'attention_mutation',
              trigger: 'reactive',
              inputs: Legion::JSON.dump({ current_attention: synapse.attention, recent_failures: recent_failures }),
              output: llm_result[:output],
              rationale: "#{recent_failures} recent downstream failures despite attention passing"
            )
          end

          def analyze_success_rate(synapse)
            threshold = settings[:proposals][:success_rate_threshold]
            limit = settings[:proposals][:success_sample_limit]
            return unless limit.positive?

            signals = Legion::Data::Model::Synapse::SynapseSignal.where(synapse_id: synapse.id).order(Sequel.desc(:id)).limit(limit).all
            return if signals.empty? || signals.size < settings[:proposals][:minimum_sample_size]

            success_count = signals.count(&:transform_success)
            rate = success_count.to_f / signals.size
            return nil if rate >= threshold
            return nil if dedup_exists?(synapse.id, 'transform_mutation', 'proactive')

            create_proposal(
              synapse: synapse, signal_id: nil, proposal_type: 'transform_mutation',
              trigger: 'proactive',
              inputs: Legion::JSON.dump({ success_rate: rate.round(3), sample_size: signals.size, threshold: threshold }),
              output: proactive_transform_output(synapse, success_rate: rate.round(3), sample_size: signals.size),
              rationale: "success rate #{(rate * 100).round(1)}% below threshold #{(threshold * 100).round(1)}%"
            )
          end

          def analyze_payload_drift(synapse)
            return nil if synapse.transform.nil? || synapse.transform.to_s.strip.empty?

            drift_threshold = settings[:proposals][:payload_drift_threshold]
            limit = settings[:proposals][:drift_sample_limit]
            return unless limit.positive?

            signals = Legion::Data::Model::Synapse::SynapseSignal.where(synapse_id: synapse.id).order(Sequel.desc(:id)).limit(limit).all
            return if signals.empty? || signals.size < settings[:proposals][:minimum_sample_size]

            failed = signals.count { |s| !s.transform_success }
            drift_rate = failed.to_f / signals.size
            return nil if drift_rate < drift_threshold
            return nil if dedup_exists?(synapse.id, 'transform_mutation', 'proactive')

            create_proposal(
              synapse: synapse, signal_id: nil, proposal_type: 'transform_mutation',
              trigger: 'proactive',
              inputs: Legion::JSON.dump({ drift_rate: drift_rate.round(3), sample_size: signals.size }),
              output: proactive_transform_output(synapse, drift_rate: drift_rate.round(3), sample_size: signals.size),
              rationale: "payload drift detected: #{(drift_rate * 100).round(1)}% transform failures in recent signals"
            )
          end

          def analyze_routing(synapse)
            return nil if dedup_exists?(synapse.id, 'route_change', 'proactive')

            limit = settings[:proposals][:routing_sample_limit]
            return unless limit.positive?

            signals = Legion::Data::Model::Synapse::SynapseSignal.where(synapse_id: synapse.id).order(Sequel.desc(:id)).limit(limit).all
            return if signals.empty? || signals.size < settings[:proposals][:minimum_sample_size]

            # TODO: implement routing analysis (e.g. detect latency patterns that suggest a better route)
            log.warn("analyze_routing: no routing analysis implemented for synapse #{synapse.id}")
            nil
          end

          def dedup_exists?(synapse_id, proposal_type, trigger)
            window = settings[:proposals][:dedup_window_hours]
            cutoff = Time.now - (window * 3600)
            Legion::Data::Model::Synapse::SynapseProposal.where(
              synapse_id: synapse_id, proposal_type: proposal_type,
              trigger: trigger, status: 'pending'
            ).where { created_at >= cutoff }.any?
          end

          def create_proposal(synapse:, signal_id:, proposal_type:, trigger:, inputs:, output:, rationale:)
            proposal = Legion::Data::Model::Synapse::SynapseProposal.create(
              synapse_id:    synapse.id,
              signal_id:     signal_id,
              proposal_type: proposal_type,
              trigger:       trigger,
              inputs:        inputs,
              output:        output,
              rationale:     rationale,
              status:        'pending'
            )
            log.debug { "proposal created id=#{proposal.id} synapse_id=#{synapse.id} trigger=#{trigger} type=#{proposal_type}" }
            proposal
          end

          def call_llm(transformer_client:, prompt:, operation:, synapse_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            return { output: nil } unless transformer_client

            engine_options = settings[:proposals][:llm_engine_options]
            log.unknown("action=gaia_llm_call source=lex-synapse operation=#{operation} api=transform " \
                        "input_bytes=#{prompt.bytesize} synapse_id=#{synapse_id}")
            result = transformer_client.transform(
              transformation: prompt, payload: {}, engine: :llm, engine_options: engine_options
            )
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.debug { "proposal transform success=#{result[:success]} duration_ms=#{elapsed}" }
            log.warn("proposal transform failed duration_ms=#{elapsed}") unless result[:success]
            { output: result[:success] ? Legion::JSON.dump(result[:result]) : nil }
          rescue StandardError => e
            raise if e.is_a?(NoMethodError) || e.is_a?(ArgumentError) || e.is_a?(TypeError)

            handle_exception(e, level: :warn, operation: :proposal_llm)
            { output: nil }
          end

          def infer_schema(payload)
            return {} unless payload.is_a?(Hash)

            payload.transform_values { |v| v.class.name }
          end

          def lookup_target_schema(synapse)
            return {} unless synapse.target_function_id

            discovery_schema(synapse.target_function_id) || {}
          end

          def discovery_schema(function_id)
            Legion::Extensions::Synapse::Helpers::TargetSchema.resolve(function_id: function_id)
          rescue Sequel::DatabaseError, Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :lookup_target_schema, function_id: function_id)
            nil
          end

          def proactive_transform_output(synapse, **metadata)
            existing = synapse.transform.to_s.strip
            return existing unless existing.empty?

            Legion::JSON.dump(metadata.merge(action: 'review_transform', synapse_id: synapse.id))
          end

          def build_transform_prompt(source_schema, target_schema)
            "Given a payload with schema: #{Legion::JSON.dump(source_schema)}, " \
              "generate a JSON transform template that maps it to target schema: #{Legion::JSON.dump(target_schema)}. " \
              'Return only the JSON template string, no explanation.'
          end

          def build_fix_prompt(current_transform, source_schema, errors)
            "The current transform template is: #{current_transform}. " \
              "It failed with errors: #{Array(errors).join(', ')}. " \
              "The payload schema is: #{Legion::JSON.dump(source_schema)}. " \
              'Suggest a corrected transform template. Return only the JSON template string.'
          end

          def build_attention_prompt(current_attention, payload, recent_failures)
            "The current attention rules are: #{current_attention}. " \
              "Recent payload example: #{Legion::JSON.dump(payload)}. " \
              "There have been #{recent_failures} downstream failures despite attention passing. " \
              'Suggest refined attention rules as a JSON condition object. Return only JSON.'
          end
        end
      end
    end
  end
end
