# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/reporting_tools'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Report
          include Legion::Logging::Helper
          extend Legion::Extensions::Synapse::Helpers::ReportingTools

          # The standalone client can load before the optional host DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :report,
                       desc: 'Summarize routing confidence and downstream outcomes for one synapse.',
                       remote_invocable: true, mcp_exposed: true, idempotent: true,
                       inputs: { type: 'object', properties: { synapse_id: { type: 'integer' } }, required: ['synapse_id'] },
                       outputs: { success: { type: :boolean }, synapse_id: { type: :integer }, confidence: { type: :number },
                                  status: { type: :string }, origin: { type: :string }, version: { type: :integer },
                                  signals_24h: { type: :integer }, success_rate: { type: :number, required: false },
                                  completed_outcomes_24h: { type: :integer }, successful_outcomes_24h: { type: :integer },
                                  failed_outcomes_24h: { type: :integer }, neutral_outcomes_24h: { type: :integer },
                                  unresolved_signals_24h: { type: :integer },
                                  evaluation_successes_24h: { type: :integer }, total_signals: { type: :integer },
                                  last_mutation: { type: :object, required: false }, error: { type: :string, required: false } }
          end

          def report(synapse_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end

            log.debug { "report synapse_id=#{synapse.id} status=#{synapse.status} version=#{synapse.version}" }
            signals = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id)
            window_start = Legion::Extensions::Synapse::Data::Model::SynapseSignal.instant(value: Time.now - 86_400)
            recent_signals = signals.where { created_at >= window_start }

            counts = recent_signals.group_and_count(:downstream_outcome).to_hash(:downstream_outcome, :count)
            total_recent = counts.values.sum
            successful = counts.fetch('success', 0)
            failed = counts.fetch('failed', 0)
            neutral = Legion::Extensions::Synapse::Data::Model::SynapseSignal::NEUTRAL_OUTCOMES.sum(counts.fetch('unverified', 0)) { |kind| counts.fetch(kind, 0) }
            completed = successful + failed
            unresolved = total_recent - completed - neutral
            success_rate = completed.positive? ? (successful.to_f / completed).round(4) : nil

            last_mutation = Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse.id).order(Sequel.desc(:id)).first

            summary = {
              success:                  true,
              synapse_id:               synapse.id,
              confidence:               synapse.confidence,
              status:                   synapse.status,
              origin:                   synapse.origin,
              version:                  synapse.version,
              signals_24h:              total_recent,
              success_rate:             success_rate,
              completed_outcomes_24h:   completed,
              successful_outcomes_24h:  successful,
              failed_outcomes_24h:      failed,
              neutral_outcomes_24h:     neutral,
              unresolved_signals_24h:   unresolved,
              evaluation_successes_24h: recent_signals.where(transform_success: true).count,
              total_signals:            signals.count,
              last_mutation:            if last_mutation
                                          {
                                            type:    last_mutation.mutation_type,
                                            trigger: last_mutation.trigger,
                                            version: last_mutation.version,
                                            outcome: last_mutation.outcome
                                          }
                                        end
            }
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("report synapse_id=#{synapse.id} signals_24h=#{total_recent} completed=#{completed} failed=#{failed} " \
                     "neutral=#{neutral} unresolved=#{unresolved} duration_ms=#{elapsed}")
            summary
          end
        end
      end
    end
  end
end
