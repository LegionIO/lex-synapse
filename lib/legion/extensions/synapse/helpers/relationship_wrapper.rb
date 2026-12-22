# frozen_string_literal: true

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module RelationshipWrapper
          extend Legion::Settings::Helper

          class << self
            def wrap(relationship)
              existing = Legion::Data::Model::Synapse::Synapse.where(relationship_id: relationship[:id]).first
              return existing if existing

              Legion::Data::Model::Synapse::Synapse.create(
                source_function_id: relationship[:trigger_function_id],
                target_function_id: relationship[:function_id],
                relationship_id:    relationship[:id],
                attention:          relationship[:conditions],
                transform:          relationship[:transformation],
                routing_strategy:   settings[:routing_strategy],
                origin:             'explicit',
                confidence:         Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: :explicit),
                status:             'active'
              )
            end

            def unwrap(synapse_id)
              synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
              return { success: false, error: 'synapse not found' } unless synapse
              return { success: false, error: 'not a wrapped relationship' } unless synapse.relationship_id

              synapse.destroy
              { success: true, relationship_id: synapse.relationship_id }
            end
          end
        end
      end
    end
  end
end
