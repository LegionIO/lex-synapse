# frozen_string_literal: true

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/json'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module RelationshipWrapper
          extend Legion::Settings::Helper

          class << self
            # Keep the original positional relationship Hash and accept Data's
            # Relationship model directly, as well as named arguments.
            def wrap(record = nil, relationship: record, **fields)
              row = relationship || fields
              id = row[:id] || row[:relationship_id]
              raise ArgumentError, 'relationship id is required' unless id

              existing = Legion::Data::Model::Synapse::Synapse.first(relationship_id: id)
              return existing if existing

              source = row[:trigger_id] || row[:trigger_function_id]
              target = row[:action_id] || row[:function_id]
              raise ArgumentError, 'relationship requires source and destination functions' unless source && target

              Legion::Data::Model::Synapse::Synapse.create(
                source_function_id: source,
                target_function_id: target,
                relationship_id:    id,
                attention:          stored_conditions(conditions: row[:conditions]),
                transform:          stored_transform(row: row),
                routing_strategy:   settings[:routing_strategy],
                origin:             'explicit',
                confidence:         Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: :explicit),
                status:             'active'
              )
            end

            def unwrap(id = nil, synapse_id: id, **)
              synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
              return { success: false, error: 'synapse not found' } unless synapse
              return { success: false, error: 'not a wrapped relationship' } unless synapse.relationship_id

              synapse.destroy
              { success: true, relationship_id: synapse.relationship_id }
            end

            private

            def stored_conditions(conditions:)
              return if conditions.nil? || conditions.to_s.strip.empty?

              rules = conditions.is_a?(String) ? Legion::JSON.load(conditions) : conditions
              return if rules.nil? || rules == {} || rules == []

              conditions.is_a?(String) ? conditions : Legion::JSON.dump(rules)
            end

            def stored_transform(row:)
              template = row[:transformation]
              return if template.nil? || template.to_s.strip.empty?

              # Tasker stores the engine separately. Older callers already
              # supplied a serialized Synapse template with its own engine.
              engine = row[:engine]
              if engine.to_s.empty?
                decoded = if template.is_a?(String) && template.lstrip.start_with?('{', '[', '"', 'null')
                            Legion::JSON.load(template)
                          else
                            template
                          end
                return if decoded.nil? || decoded == {} || decoded == []
                if decoded.is_a?(Hash) && (decoded.key?(:template) || decoded.key?(:transformation))
                  return template.is_a?(String) ? template : Legion::JSON.dump(decoded)
                end

                template = decoded
              end

              Legion::JSON.dump({ template: template, engine: engine, schema: row[:schema] }.compact)
            end
          end
        end
      end
    end
  end
end
