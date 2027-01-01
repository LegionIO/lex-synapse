# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/relationship_wrapper'
require 'legion/extensions/synapse/helpers/technical_canary'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Mutate
          include Legion::Logging::Helper
          extend self

          VALID_MUTATION_TYPES = %w[attention_adjusted transform_adjusted route_changed confidence_changed].freeze
          VALID_TRIGGERS = %w[hebbian pain dream gaia manual].freeze

          def mutate(synapse_id:, mutation_type:, changes:, trigger:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end
            if Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: synapse.values)
              return { success: false, error: 'a technical canary has a fixed measurement contract' }
            end

            unless VALID_MUTATION_TYPES.include?(mutation_type)
              log.warn("mutate rejected synapse_id=#{synapse_id} invalid mutation_type=#{mutation_type}")
              return { success: false, error: "invalid mutation_type: #{mutation_type}" }
            end
            unless VALID_TRIGGERS.include?(trigger)
              log.warn("mutate rejected synapse_id=#{synapse_id} invalid trigger=#{trigger}")
              return { success: false, error: "invalid trigger: #{trigger}" }
            end

            log.debug { "mutate synapse_id=#{synapse_id} type=#{mutation_type} trigger=#{trigger}" }
            result = synapse.db.transaction do
              synapse.lock!
              if Legion::Extensions::Synapse::Helpers::RelationshipWrapper.rule_change_blocked?(synapse: synapse.values, type: mutation_type)
                log.warn("mutate rejected synapse_id=#{synapse_id} type=#{mutation_type} reason=relationship_rule")
                next { success: false, reason: :relationship_rule, error: 'the registered relationship owns this rule' }
              end

              before_state = snapshot(synapse)
              new_version = [synapse.version,
                             Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse.id).max(:version) || 1].max + 1
              apply_changes(synapse, mutation_type, changes)
              synapse.update(version: new_version)
              after_state = snapshot(synapse)

              Legion::Extensions::Synapse::Data::Model::SynapseMutation.create(
                synapse_id:    synapse.id,
                version:       new_version,
                created_at:    Legion::Extensions::Synapse::Data::Model::SynapseMutation.instant(value: Time.now),
                mutation_type: mutation_type,
                before_state:  Legion::JSON.dump(before_state),
                after_state:   Legion::JSON.dump(after_state),
                trigger:       trigger
              )

              { success: true, version: new_version, synapse_id: synapse.id }
            end
            return result unless result[:success]

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("mutate synapse_id=#{synapse_id} type=#{mutation_type} version=#{result[:version]} duration_ms=#{elapsed}")
            result
          end

          private

          def snapshot(synapse)
            {
              attention:        synapse.attention,
              transform:        synapse.transform,
              routing_strategy: synapse.routing_strategy,
              confidence:       synapse.confidence,
              status:           synapse.status,
              version:          synapse.version
            }
          end

          def apply_changes(synapse, mutation_type, changes)
            case mutation_type
            when 'attention_adjusted'
              synapse.update(attention: changes[:attention]) if changes[:attention]
            when 'transform_adjusted'
              synapse.update(transform: changes[:transform]) if changes[:transform]
            when 'route_changed'
              synapse.update(routing_strategy: changes[:routing_strategy]) if changes[:routing_strategy]
            when 'confidence_changed'
              synapse.update(confidence: changes[:confidence]) if changes[:confidence]
            end
          end
        end
      end
    end
  end
end
