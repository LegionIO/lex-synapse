# frozen_string_literal: true

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/technical_canary'
require 'legion/data/model'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module RelationshipWrapper
          extend Legion::Settings::Helper
          extend Legion::Logging::Helper

          REVIEW_NAME = 'gaia.workflow.review'
          REVIEW_TYPE = 'synapse_review'
          REVIEW_SOURCE = 'Legion::Extensions::Agentic::Executive::Runners::Goals'
          REVIEW_TARGET = 'Legion::Extensions::Synapse::Runners::GaiaReport'
          REVIEW_FUNCTION = 'review_workflow'

          class << self
            # Only an explicitly selected, registered relationship can affect dispatch.
            def status(relationship_id:, include_disabled: false, **)
              return { success: false, reason: :invalid_id } unless relationship_id.is_a?(Integer) && relationship_id.positive?

              row = Legion::Data::Model::Relationship[relationship_id]
              inspect_relationship(row: row, include_disabled: include_disabled).merge(relationship_id: relationship_id)
            end

            def enroll(relationship_id:, **)
              return { success: false, reason: :invalid_id } unless relationship_id.is_a?(Integer) && relationship_id.positive?

              model = Legion::Data::Model::Relationship
              options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
              model.db.transaction(savepoint: true, **options) do
                row = model.where(id: relationship_id).for_update.first
                checked = inspect_relationship(row: row, include_disabled: false).merge(relationship_id: relationship_id)
                next checked unless checked[:success]
                next checked.merge(created: false) if checked[:enrolled]

                wrapped = wrap(relationship: row)
                checked.merge(enrolled: true, created: true, synapse_id: wrapped.id)
              end
            end

            def review_route?(synapse:, **)
              return false unless synapse[:relationship_id] && Array(Legion::Data::Models.loaded_models).include?('relationship')

              Legion::Data::Model::Relationship.where(id: synapse[:relationship_id])
                                               .where(Sequel.|({ relationship_type: REVIEW_TYPE }, { name: REVIEW_NAME })).any?
            end

            def fixed_route?(synapse:, **)
              review_route?(synapse: synapse) || Legion::Extensions::Synapse::Helpers::TechnicalCanary.route?(synapse: synapse)
            end

            # Tasker hands an enrolled relationship to Synapse once. Its
            # declared conditions and mapping still apply at every score.
            # Standalone callers can use Synapse without a Tasker catalog.
            def declared_rules(synapse:, **)
              return {} unless synapse[:relationship_id] && Array(Legion::Data::Models.loaded_models).include?('relationship')

              row = Legion::Data::Model::Relationship[id: synapse[:relationship_id], active: true,
                                                      trigger_id: synapse[:source_function_id], action_id: synapse[:target_function_id]]
              return unless row

              { attention: stored_conditions(conditions: row[:conditions]), transform: stored_transform(row: row) }.compact
            end

            def effective_rules(synapse:, **)
              unless synapse[:relationship_id] && Array(Legion::Data::Models.loaded_models).include?('relationship')
                return { declared: {}, rules: { attention: synapse[:attention], transform: synapse[:transform] } }
              end

              row = Legion::Data::Model::Relationship[id: synapse[:relationship_id], active: true,
                                                      trigger_id: synapse[:source_function_id], action_id: synapse[:target_function_id]]
              return unless row

              declared = { attention: stored_conditions(conditions: row[:conditions]), transform: stored_transform(row: row) }
              rules = declared.transform_keys(&:to_sym)
              rules.each_key do |field|
                next if rules[field]

                rules[field] = synapse[field] if learned_override?(synapse: synapse, field: field)
              end
              { declared: declared.compact, rules: rules }
            end

            def rule_change_blocked?(synapse:, type:, **)
              field = case type
                      when 'attention_adjusted', 'attention_mutation' then :attention
                      when 'transform_adjusted', 'transform_mutation', 'llm_transform' then :transform
                      else return false
                      end
              rules = declared_rules(synapse: synapse)
              rules.nil? || rules.key?(field)
            end

            # Tasker uses the same activation boundary before dispatching a
            # delayed review. Older relationships had no options at all.
            def review_cutoff(options:, **)
              return 0 if options.nil?
              return unless options.is_a?(String)

              fields = Legion::JSON.load(options)
              return unless fields.is_a?(Hash) && fields.keys == [:after_task_id]

              id = fields[:after_task_id]
              id if id.is_a?(Integer) && !id.negative?
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :validate_review_cutoff)
              nil
            end

            def active_functions(**)
              functions = Sequel[:functions]
              runners = Sequel[:runners]
              extensions = Sequel[:extensions]
              Legion::Data::Model::Function
                .join(:runners, id: functions[:runner_id]).join(:extensions, id: runners[:extension_id])
                .where(functions[:active] => true, runners[:active] => true, extensions[:active] => true)
                .select(functions[:id], functions[:name], functions[:remote_invocable], runners[:namespace], extensions[:name].as(:extension))
                .naked
            end

            # Accept a Data relationship model or a plain relationship Hash
            # through the required named input.
            def wrap(relationship:, **)
              row = relationship
              id = row[:id] || row[:relationship_id]
              raise ArgumentError, 'relationship id is required' unless id

              existing = Legion::Extensions::Synapse::Data::Model::Synapse.first(relationship_id: id)
              return existing if existing

              source = row[:trigger_id] || row[:trigger_function_id]
              target = row[:action_id] || row[:function_id]
              raise ArgumentError, 'relationship requires source and destination functions' unless source && target

              Legion::Extensions::Synapse::Data::Model::Synapse.create(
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

            def unwrap(synapse_id:, **)
              synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
              return { success: false, error: 'synapse not found' } unless synapse
              return { success: false, error: 'not a wrapped relationship' } unless synapse.relationship_id

              synapse.destroy
              { success: true, relationship_id: synapse.relationship_id }
            end

            private

            def learned_override?(synapse:, field:)
              current = synapse[field]
              return false if current.nil?

              Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse[:id]).order(Sequel.desc(:version))
                                                                       .select_map(:after_state).each do |state|
                next unless state.is_a?(String)

                decoded = Legion::JSON.load(state)
                return decoded[field] == current if decoded.is_a?(Hash) && decoded.key?(field)
              end
              false
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :read_learned_override, synapse_id: synapse[:id])
              false
            end

            def inspect_relationship(row:, include_disabled:)
              return { success: false, reason: :missing } unless row
              return { success: false, reason: :disabled } unless include_disabled || row[:active]

              source, target = registered_functions(row: row)
              return { success: false, reason: :unavailable } unless source && target && target[:remote_invocable]
              return { success: false, reason: :invalid_canary } unless valid_canary_binding?(row: row, source: source, target: target)

              review = review_destination?(row: row, target: target)
              cutoff = review_cutoff(options: row[:options]) if review
              return { success: false, reason: :invalid_review } if review && !review_edge?(row: row, source: source, target: target, cutoff: cutoff)

              routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: row.id).limit(2).all
              return { success: false, reason: :conflicting_route } unless compatible_routes?(routes: routes, row: row, review: review)

              result = { success: true, enrolled: routes.one?, synapse_id: routes.first&.id, source_function_id: source[:id], target_function_id: target[:id] }
              result[:after_task_id] = cutoff if review && row[:options]
              result
            end

            def registered_functions(row:)
              ids = row.values.values_at(:trigger_id, :action_id)
              matches = active_functions.where(Sequel[:functions][:id] => ids).to_hash(:id)
              matches.values_at(*ids)
            end

            def valid_canary_binding?(row:, source:, target:)
              return true unless row[:name] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::NAME ||
                                 row[:relationship_type] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::TYPE ||
                                 target[:namespace] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::TARGET
              return false unless Legion::Extensions::Synapse::Helpers::TechnicalCanary.valid?(row: row.values, source: source, target: target)

              Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: row.id).exclude(attention: nil, transform: nil).none?
            end

            def review_destination?(row:, target:)
              row[:name] == REVIEW_NAME || row[:relationship_type] == REVIEW_TYPE ||
                (target[:namespace] == REVIEW_TARGET && target[:name] == REVIEW_FUNCTION)
            end

            def review_edge?(row:, source:, target:, cutoff:)
              return false if cutoff.nil?
              return false unless row[:name] == REVIEW_NAME && row[:relationship_type] == REVIEW_TYPE
              return false if row[:active] && row[:status] != 'active'
              return false if row[:chain_id] || row[:debug]
              return false unless source[:remote_invocable] == false
              return false unless source.values_at(:extension, :namespace, :name) == ['agentic_executive', REVIEW_SOURCE, 'advance']
              return false unless target.values_at(:extension, :namespace, :name) == ['synapse', REVIEW_TARGET, REVIEW_FUNCTION]
              return false unless row[:allow_new_chains] && row[:delay].zero? && row[:transformation].nil? && row[:engine].nil?

              ready_condition?(value: row[:conditions])
            end

            def compatible_routes?(routes:, row:, review:)
              return true if routes.empty?
              return false unless routes.one?

              route = routes.first
              return false unless route.source_function_id == row[:trigger_id] && route.target_function_id == row[:action_id]
              return false unless route.origin == 'explicit' && route.status == 'active'

              !review || (route.transform.nil? && ready_condition?(value: route.attention))
            end

            def ready_condition?(value:)
              value.is_a?(String) && Legion::JSON.load(value) == { all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] }
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :validate_review_condition)
              false
            end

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

              Legion::JSON.dump({ template: template, engine: engine }.compact)
            end
          end
        end
      end
    end
  end
end
