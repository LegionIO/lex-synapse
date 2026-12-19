# frozen_string_literal: true

require 'legion/extensions/synapse/data/models/synapse'
require 'legion/extensions/synapse/data/models/synapse_mutation'
require 'legion/extensions/synapse/data/models/synapse_signal'
require 'legion/extensions/synapse/helpers/reporting_tools'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Report
          extend Legion::Extensions::Synapse::Helpers::ReportingTools

          # The standalone client can load before the optional host DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :report,
                       desc: 'Summarize routing confidence and downstream outcomes for one synapse.',
                       remote_invocable: true, mcp_exposed: true, idempotent: true,
                       inputs: { type: 'object', properties: { synapse_id: { type: 'integer' } }, required: ['synapse_id'] },
                       outputs: { success: { type: :boolean }, synapse_id: { type: :integer }, confidence: { type: :number },
                                  status: { type: :string }, signals_24h: { type: :integer }, success_rate: { type: :number } }
          end

          def report(synapse_id:, **)
            Legion::Extensions::Synapse::Data::Model.define_synapse_model
            Legion::Extensions::Synapse::Data::Model.define_synapse_mutation_model
            Legion::Extensions::Synapse::Data::Model.define_synapse_signal_model
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            return { success: false, error: 'synapse not found' } unless synapse

            signals = synapse.signals_dataset
            window_start = Time.now - 86_400
            recent_signals = signals.where { created_at >= window_start }

            total_recent = recent_signals.count
            successful = recent_signals.where(downstream_outcome: 'success').count
            failed = recent_signals.where(downstream_outcome: 'failed').count
            completed = successful + failed
            success_rate = completed.positive? ? (successful.to_f / completed).round(4) : nil

            last_mutation = synapse.mutations_dataset.order(Sequel.desc(:id)).first

            {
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
              unresolved_signals_24h:   total_recent - completed,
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
          end
        end
      end
    end
  end
end
