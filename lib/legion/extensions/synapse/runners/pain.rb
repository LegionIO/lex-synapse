# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/technical_canary'
require 'legion/extensions/synapse/helpers/workflow_review'
require 'legion/extensions/synapse/runners/revert'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Pain
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          include Legion::Extensions::Synapse::Runners::Revert

          def handle_pain(synapse_id:, task_id: nil, signal_id: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end

            if Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: synapse.values)
              return { success: false, error: 'a technical canary requires a verified destination outcome' }
            end

            log.debug { "handle_pain synapse_id=#{synapse_id} task_id=#{task_id} signal_id=#{signal_id}" }
            correlation = resolve_failure_signal(synapse: synapse, task_id: task_id, signal_id: signal_id)
            if correlation[:error]
              log.warn("handle_pain rejected synapse_id=#{synapse_id} reason=#{correlation[:error]}")
              return correlation
            end

            task_id = correlation[:task_id]
            signal_id = correlation[:signal_id]

            # Claim the outcome and its penalty together; revert runs after this transaction.
            new_confidence = record_failure(synapse: synapse, task_id: task_id, signal_id: signal_id)
            unless new_confidence
              log.debug("handle_pain duplicate signal_id=#{signal_id} task_id=#{task_id}")
              return { success: true, duplicate: true }
            end

            threshold = settings[:pain][:consecutive_failure_threshold]
            consecutive = count_consecutive_failures(synapse: synapse, limit: threshold)

            result = { success: true, confidence: new_confidence, consecutive_failures: consecutive }

            if threshold.positive? && consecutive >= threshold
              log.warn("handle_pain reverting synapse_id=#{synapse_id} failures=#{consecutive} threshold=#{threshold}")
              result[:action] = :auto_revert
              revert_result = revert(synapse_id: synapse_id, trigger: 'pain')
              result[:reverted] = revert_result[:success] == true
              if result[:reverted]
                synapse.refresh
                new_confidence = synapse.confidence
                result[:confidence] = new_confidence
              end
            end

            # Check if confidence dropped below autonomy threshold
            new_mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: new_confidence)
            result[:mode] = new_mode

            # Dampen if failure rate is extreme
            if should_dampen_from_pain?(synapse)
              synapse.update(status: 'dampened')
              log.warn("handle_pain dampened synapse_id=#{synapse_id} failures=#{consecutive}")
              result[:dampened] = true
            end

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("handle_pain synapse_id=#{synapse_id} confidence=#{new_confidence} mode=#{new_mode} " \
                     "consecutive=#{consecutive} reverted=#{result[:reverted] == true} duration_ms=#{elapsed}")
            result
          end

          private

          def resolve_failure_signal(synapse:, task_id:, signal_id:)
            return {} unless task_id || signal_id

            match = signal_id ? { id: signal_id } : { task_id: task_id }
            signals = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).where(match).limit(2).all
            return { success: false, error: 'task requires one correlated evaluation signal' } unless signals.one?

            signal = signals.first
            return { success: false, error: 'signal belongs to a different task' } if task_id && signal.task_id != task_id

            { task_id: signal.task_id, signal_id: signal.id }
          end

          def record_failure(synapse:, task_id:, signal_id:)
            synapse.db.transaction do
              overlap = Legion::Extensions::Synapse::Data::Model::SynapseSignal.observation_overlap?(
                synapse_id: synapse.id, task_id: task_id, signal_id: signal_id
              )
              if signal_id
                changed = Legion::Extensions::Synapse::Helpers::WorkflowReview.signals_awaiting_failure
                                                                              .where(id: signal_id, synapse_id: synapse.id, task_id: task_id)
                                                                              .update(downstream_outcome: 'failed', success_credit_pending: false)
                next if changed.zero?

                if overlap
                  log.warn("observation outcome unassessed signal_id=#{signal_id} task_id=#{task_id} reason=legacy_overlap")
                  next
                end
              else
                Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
                  synapse_id: synapse.id, passed_attention: true, transform_success: true, downstream_outcome: 'failed'
                )
              end
              Legion::Extensions::Synapse::Helpers::Confidence.adjust_persisted(synapse: synapse, event: :failure)
            end
          end

          def count_consecutive_failures(synapse:, limit:)
            return 0 unless limit.positive?

            recent = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id)
                                                                            .where(downstream_outcome: Legion::Extensions::Synapse::Helpers::Confidence::VALID_OUTCOMES)
                                                                            .order(Sequel.desc(:id))
                                                                            .limit(limit)
                                                                            .all
            recent.take_while { |s| s.downstream_outcome == 'failed' }.size
          end

          def should_dampen_from_pain?(synapse)
            pain = settings[:pain]
            window = pain[:dampening_window_seconds]
            return false unless window.positive?

            window_start = Legion::Extensions::Synapse::Data::Model::SynapseSignal.instant(value: Time.now - window)
            recent = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id)
                                                                            .where(downstream_outcome: 'failed')
                                                                            .where { created_at >= window_start }
                                                                            .count
            # Stored baselines are in signals per minute.
            baseline_signals = [synapse.baseline_throughput * window / 60.0, pain[:minimum_baseline_signals]].max
            recent > (baseline_signals * pain[:dampening_multiplier])
          end
        end
      end
    end
  end
end
