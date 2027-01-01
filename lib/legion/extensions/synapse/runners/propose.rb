# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/synapse/helpers/target_schema'

require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/helpers/relationship_wrapper'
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
            return { proposals: [] } if Legion::Extensions::Synapse::Helpers::RelationshipWrapper.fixed_route?(synapse: synapse.values)

            unless transformer_client
              log.warn("propose_reactive skipped reason=transformer_unavailable signal_id=#{signal_id}")
              return { proposals: [] }
            end

            log.debug { "propose_reactive synapse_id=#{synapse.id} signal_id=#{signal_id} transform_success=#{transform_result[:success]}" }
            proposals = []

            unless attention_result[:passed] == true
              review = review_filter(synapse: synapse, payload: payload, signal_id: signal_id, transformer_client: transformer_client)
              return { proposals: [review].compact }
            end

            if synapse.transform.to_s.strip.empty?
              proposals << propose_llm_transform(synapse, payload, signal_id, transformer_client) unless dedup_exists?(synapse.id, 'llm_transform', 'reactive')
            elsif transform_result[:success] == false && !dedup_exists?(synapse.id, 'transform_mutation', 'reactive')
              proposals << propose_transform_fix(synapse, payload, signal_id, transform_result, transformer_client)
            end

            proposals << propose_attention_adjustment(synapse, payload, signal_id, transformer_client)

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

            Legion::Extensions::Synapse::Data::Model::Synapse.where(status: 'active').order(:id).all.each do |synapse|
              break if all_proposals.size >= max_per_run
              next unless Legion::Extensions::Synapse::Helpers::Confidence.can_self_modify?(confidence: synapse.confidence)
              next if Legion::Extensions::Synapse::Helpers::RelationshipWrapper.fixed_route?(synapse: synapse.values)

              transform = analyze_success_rate(synapse) || analyze_payload_drift(synapse)
              all_proposals << transform if transform
              next if all_proposals.size >= max_per_run

              route = analyze_routing(synapse)
              all_proposals << route if route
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

          def review_filter(synapse:, payload:, signal_id:, transformer_client:)
            return if dedup_exists?(synapse.id, 'attention_mutation', 'reactive')

            schema = infer_schema(payload)
            prompt = "An attention rule declined this input before transformation. The rule is #{synapse.attention}. " \
                     "The input schema is #{Legion::JSON.dump(schema)}. Suggest one check that would confirm whether this " \
                     'decision was appropriate. Return a JSON object with a question and an expected observation.'
            result = call_llm(transformer_client: transformer_client, prompt: prompt, operation: __method__, synapse_id: synapse.id)
            create_proposal(synapse: synapse, signal_id: signal_id, proposal_type: 'attention_mutation', trigger: 'reactive',
                            inputs: Legion::JSON.dump({ payload_schema: schema }), output: result[:output], review_only: true,
                            rationale: 'attention declined the input before transformation')
          end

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
            return if dedup_exists?(synapse.id, 'attention_mutation', 'reactive')

            context_limit = settings[:proposals][:failure_context_limit]
            failures = completed_outcomes(synapse: synapse, limit: [threshold, context_limit].max).count('failed')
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

            signals = transform_attempts(synapse: synapse, limit: limit)
            return if signals.empty? || signals.size < settings[:proposals][:minimum_sample_size]

            success_count = signals.count(true)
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

            signals = transform_attempts(synapse: synapse, limit: limit)
            return if signals.empty? || signals.size < settings[:proposals][:minimum_sample_size]

            failed = signals.count(false)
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

          def transform_attempts(synapse:, limit:)
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id, passed_attention: true)
                                                                   .reverse_order(:id).limit(limit).select_map(:transform_success)
          end

          def completed_outcomes(synapse:, limit:)
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id, downstream_outcome: %w[success failed])
                                                                   .reverse_order(:id).limit(limit).select_map(:downstream_outcome)
          end

          def analyze_routing(synapse)
            limit = settings[:proposals][:routing_sample_limit]
            return unless limit.positive?
            return if dedup_exists?(synapse.id, 'route_change', 'proactive')

            outcomes = completed_outcomes(synapse: synapse, limit: limit)
            return if outcomes.empty? || outcomes.size < settings[:proposals][:minimum_sample_size]

            failed = outcomes.count('failed')
            success_rate = (outcomes.size - failed).to_f / outcomes.size
            return if success_rate >= settings[:proposals][:success_rate_threshold]

            create_proposal(
              synapse: synapse, signal_id: nil, proposal_type: 'route_change', trigger: 'proactive',
              inputs: Legion::JSON.dump({ completed: outcomes.size, failed: failed, success_rate: success_rate.round(4) }),
              output: Legion::JSON.dump({ action: 'review_route', synapse_id: synapse.id }),
              rationale: "#{failed} of #{outcomes.size} completed downstream tasks failed"
            )
          end

          def dedup_exists?(synapse_id, proposal_type, trigger)
            window = settings[:proposals][:dedup_window_hours]
            cutoff = Time.now - (window * 3600)
            Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
              synapse_id: synapse_id, proposal_type: proposal_type,
              trigger: trigger, status: 'pending'
            ).where { created_at >= cutoff }.any?
          end

          def create_proposal(synapse:, signal_id:, proposal_type:, trigger:, inputs:, output:, rationale:, review_only: false)
            return if output.nil?

            # Diagnostics and malformed model replies cannot become a live
            # rule through a subsequent low-impact conflict check.
            review_only ||= trigger == 'proactive' || !concrete_rule?(type: proposal_type, candidate: Legion::JSON.load(output))
            review_only ||= Legion::Extensions::Synapse::Helpers::RelationshipWrapper.rule_change_blocked?(synapse: synapse.values, type: proposal_type)
            proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal.create(
              synapse_id:      synapse.id,
              signal_id:       signal_id,
              proposal_type:   proposal_type,
              trigger:         trigger,
              inputs:          inputs,
              output:          output,
              rationale:       rationale,
              status:          'pending',
              challenge_state: review_only ? 'review_only' : nil
            )
            log.debug { "proposal created id=#{proposal.id} synapse_id=#{synapse.id} trigger=#{trigger} type=#{proposal_type}" }
            proposal.values
          end

          def concrete_rule?(type:, candidate:)
            return false unless candidate.is_a?(Hash)
            return candidate.size == 1 && %i[all any].any? { |group| candidate[group].is_a?(Array) } if type == 'attention_mutation'

            template = candidate[:template] || candidate[:transformation]
            template.is_a?(Hash) || (template.is_a?(String) && !template.strip.empty?)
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
            raise if e.is_a?(NameError) || e.is_a?(ArgumentError) || e.is_a?(TypeError)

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
            Legion::JSON.dump(metadata.merge(action: 'review_transform', synapse_id: synapse.id))
          end

          def build_transform_prompt(source_schema, target_schema)
            "Given a payload with schema: #{Legion::JSON.dump(source_schema)}, " \
              "generate a JSON transform template that maps it to target schema: #{Legion::JSON.dump(target_schema)}. " \
              'Return a JSON object with a template and an engine. Use a JSONPath selector when the input already contains the required object.'
          end

          def build_fix_prompt(current_transform, source_schema, errors)
            "The current transform template is: #{current_transform}. " \
              "It failed with errors: #{Array(errors).join(', ')}. " \
              "The payload schema is: #{Legion::JSON.dump(source_schema)}. " \
              'Suggest a corrected transformation. Return a JSON object with a template and an engine.'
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
