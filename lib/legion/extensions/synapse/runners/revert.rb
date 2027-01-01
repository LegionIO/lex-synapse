# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/technical_canary'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Revert
          include Legion::Logging::Helper

          def revert(synapse_id:, to_version: nil, mutation_id: nil, trigger: 'pain', **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end

            if Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: synapse.values)
              return { success: false, error: 'a technical canary has a fixed measurement contract' }
            end

            if mutation_id && to_version
              log.warn("revert rejected synapse_id=#{synapse_id} reason=conflicting_targets")
              return { success: false, error: 'provide mutation_id or to_version, not both' }
            end

            log.debug { "revert synapse_id=#{synapse_id} to_version=#{to_version} mutation_id=#{mutation_id} trigger=#{trigger}" }
            result = restore_mutation(synapse: synapse, mutation_id: mutation_id, to_version: to_version, trigger: trigger)
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if result[:success]
              log.info("revert synapse_id=#{synapse_id} restored_version=#{result[:reverted_to]} duration_ms=#{elapsed}")
            else
              log.warn("revert rejected synapse_id=#{synapse_id} reason=#{result[:error]} duration_ms=#{elapsed}")
            end
            result
          end

          private

          def restore_mutation(synapse:, mutation_id:, to_version:, trigger:)
            synapse.db.transaction do
              synapse.lock!
              mutation_version = to_version || synapse.version
              next { success: false, error: 'no previous version' } if !mutation_id && mutation_version < 2

              history = Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse.id)
              candidates = (mutation_id ? history.where(id: mutation_id) : history.where(version: mutation_version)).limit(2).all
              next { success: false, error: "mutation version or ID not found: #{mutation_id || mutation_version}" } if candidates.empty?
              next { success: false, error: 'ambiguous mutation version; provide mutation_id' } if candidates.size > 1

              mutation = candidates.first
              mutation_version = mutation.version
              before_state = Legion::JSON.load(mutation.before_state)
              restored_version = before_state[:version] || (mutation_version - 1)
              revert_version = [synapse.version,
                                Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse.id).max(:version) || 1].max + 1
              current_state = synapse.values.slice(:attention, :transform, :routing_strategy, :confidence, :status, :version)
              synapse.update(
                attention:        before_state[:attention],
                transform:        before_state[:transform],
                routing_strategy: before_state[:routing_strategy],
                confidence:       before_state[:confidence] || synapse.confidence,
                status:           before_state[:status] || synapse.status,
                version:          restored_version
              )

              mutation.update(outcome: 'reverted')
              restored_state = synapse.values.slice(:attention, :transform, :routing_strategy, :confidence, :status, :version)
              Legion::Extensions::Synapse::Data::Model::SynapseMutation.create(
                synapse_id:    synapse.id,
                version:       revert_version,
                created_at:    Legion::Extensions::Synapse::Data::Model::SynapseMutation.instant(value: Time.now),
                mutation_type: 'confidence_changed',
                before_state:  Legion::JSON.dump(current_state),
                after_state:   Legion::JSON.dump(restored_state),
                trigger:       trigger,
                outcome:       'reverted'
              )

              { success: true, reverted_to: restored_version, synapse_id: synapse.id }
            end
          end
        end
      end
    end
  end
end
