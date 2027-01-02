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
          INSTALL_RECEIPT_FIELDS = %i[active adopted_before chain_id definition_digest relationship_ids revision success].freeze
          RELATIONSHIP_RECEIPT_FIELDS = %i[id chain_id trigger_id action_id name conditions transformation engine delay allow_new_chains active
                                           status relationship_type options debug].freeze
          PRESERVED_RECEIPT_FIELDS = %i[id trigger_id action_id name conditions transformation engine delay debug].freeze

          class << self
            # Only an explicitly selected, registered relationship can affect dispatch.
            def status(relationship_id:, include_disabled: false, **)
              return { success: false, reason: :invalid_id } unless relationship_id.is_a?(Integer) && relationship_id.positive?

              row = Legion::Data::Model::Relationship[relationship_id]
              inspect_relationship(row: row, include_disabled: include_disabled).merge(relationship_id: relationship_id)
            end

            def enroll(relationship_id:, install_receipt: nil, **)
              return { success: false, reason: :invalid_id } unless relationship_id.is_a?(Integer) && relationship_id.positive?

              saved = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: relationship_id).limit(2).all
              if install_receipt.nil? && saved.any? { |route| !route.values[:observation_binding].nil? }
                return status(relationship_id: relationship_id).merge(created: false)
              end

              receipt = validated_install_receipt(relationship_id: relationship_id, receipt: install_receipt) if install_receipt
              return receipt unless receipt.nil? || receipt[:success]

              model = Legion::Data::Model::Relationship
              options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
              model.db.transaction(savepoint: true, **options) do
                row = model.where(id: relationship_id).for_update.first
                next enroll_receipt(row: row, receipt: receipt, relationship_id: relationship_id) if receipt

                checked = inspect_relationship(row: row, include_disabled: false).merge(relationship_id: relationship_id)
                next checked unless checked[:success]
                next checked.merge(created: false) if checked[:enrolled]

                wrapped = wrap(relationship: row)
                checked.merge(enrolled: true, created: true, synapse_id: wrapped.id)
              end
            end

            # The persisted owner binding is evidence only when the native
            # Loader still reports the exact stored graph revision.
            def observation_binding(synapse:, include_disabled: false, **)
              saved = observation_record(synapse: synapse)
              return unless saved

              binding = decoded_binding(raw: saved.values[:observation_binding])
              return unless binding

              edge = binding_edge(saved: saved, binding: binding, include_disabled: include_disabled)
              chain = binding_chain(binding: binding, include_disabled: include_disabled)
              return unless edge && chain
              return unless [chain.class.db, saved.class.db].all? { |db| db.equal?(edge.class.db) }
              return unless binding_endpoints?(edge: edge) && binding_snapshot?(binding: binding, chain: chain)

              binding
            rescue Legion::JSON::ParseError, Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :read_observation_binding)
              nil
            end

            # Preserve the exact Loader receipt only when the owner supplied
            # it during installation. Historical rows stay unavailable rather
            # than synthesizing an inverse from current graph state.
            def install_receipt(synapse:, **)
              return unless Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:install_receipt)

              saved = observation_record(synapse: synapse)
              raw = saved&.values&.[](:install_receipt)
              return unless raw.is_a?(String)

              receipt = Legion::JSON.load(raw)
              return unless install_receipt_shape?(relationship_id: saved[:relationship_id], receipt: receipt)
              return unless receipt[:adopted_before].is_a?(Array)

              receipt
            rescue Legion::JSON::ParseError, Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :read_install_receipt)
              nil
            end

            # Clear an observer binding only after the native Loader has already
            # restored the exact legacy relationship from its original receipt.
            # This operation never changes a relationship or graph row.
            def restore_legacy_binding(relationship_id:, receipt:, expected_revision:, dry_run: false, **)
              failure = { success: false, reason: :unverified_legacy_restore, relationship_id: relationship_id }
              return failure unless valid_legacy_restore_request?(relationship_id: relationship_id, expected_revision: expected_revision)
              return failure unless Array(Legion::Data::Models.loaded_models).include?('chain')

              receipt_parts = legacy_receipt_parts(relationship_id: relationship_id, receipt: receipt)
              return failure unless receipt_parts

              records = legacy_restore_records(relationship_id: relationship_id, chain_id: receipt_parts[:chain_id])
              return failure unless records

              row, synapse, chain = records.values_at(:row, :synapse, :chain)
              return failure unless restored_legacy_row?(row: row, before: receipt_parts[:before])
              return failure unless restored_chain_snapshot?(chain: chain, expected_revision: expected_revision)

              binding = decoded_binding(raw: synapse[:observation_binding])
              return failure unless binding.nil? || binding == receipt_parts[:binding]
              return failure unless matching_persisted_receipt?(synapse: synapse, receipt: receipt)

              result = { success: true, relationship_id: relationship_id, synapse_id: synapse.id, chain_id: chain.id,
                         revision: expected_revision, binding_cleared: !binding.nil?, changed: false, dry_run: dry_run }
              return result if dry_run || binding.nil?

              original = synapse[:observation_binding]
              changed = synapse.class.where(id: synapse.id, observation_binding: original).update(observation_binding: nil)
              return failure.merge(reason: :concurrent_binding_change) if changed.zero?

              result.merge(changed: true)
            rescue Legion::JSON::ParseError, Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :restore_legacy_binding, relationship_id: relationship_id)
              failure
            end

            def valid_scope_kind?(value:, **)
              value.nil? || (value.is_a?(String) && !value.strip.empty? && value.bytesize <= 512)
            end

            def owner_scope_kind(options:, **)
              return if options.nil?

              fields = Legion::JSON.load(options)
              fields[:scope_kind] if fields.is_a?(Hash)
            end

            def conversion(relationship_id:, chain_id:, expected_revision:, include_disabled: false, scope_kind: nil, **)
              result = { success: false, relationship_id: relationship_id, chain_id: chain_id, synapse_id: nil,
                         before: nil, after: nil, provenance: {}, after_task_id: nil, loader_preview: nil, conflicts: [] }
              unless relationship_id.is_a?(Integer) && relationship_id.positive? && chain_id.is_a?(Integer) && chain_id.positive?
                return result.merge(reason: :conflict, conflicts: [:identity])
              end
              return result.merge(reason: :conflict, conflicts: [:scope_kind]) unless valid_scope_kind?(value: scope_kind)
              unless expected_revision.nil? || (expected_revision.is_a?(String) && !expected_revision.empty?)
                return result.merge(reason: :conflict, conflicts: [:expected_revision])
              end
              unless Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:observation_binding) &&
                     Array(Legion::Data::Models.loaded_models).include?('chain')
                return result.merge(reason: :unavailable, conflicts: [:observation_binding])
              end

              records = conversion_records(result: result, relationship_id: relationship_id, chain_id: chain_id, include_disabled: include_disabled)
              return result unless records
              return result unless project_conversion(result: result, row: records[:row], route: records[:route], chain_id: chain_id,
                                                      include_disabled: include_disabled)

              definition = conversion_definition(chain: records[:chain], selected: result[:after], scope_kind: scope_kind)
              return result.merge(reason: :conflict, conflicts: [:definition]) unless definition

              result[:definition] = definition
              preview_conversion(result: result, definition: definition, expected_revision: expected_revision)
            rescue Legion::JSON::ParseError, Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :preview_observation_conversion, relationship_id: relationship_id)
              result.merge(reason: :conflict, conflicts: [:stored_definition])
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
            def declared_rules(synapse:, include_disabled: false, **)
              return {} unless synapse[:relationship_id] && Array(Legion::Data::Models.loaded_models).include?('relationship')

              rows = Legion::Data::Model::Relationship.where(id: synapse[:relationship_id], trigger_id: synapse[:source_function_id],
                                                             action_id: synapse[:target_function_id])
              rows = rows.where(active: true) unless include_disabled
              row = rows.first
              return unless row

              { attention: stored_conditions(conditions: row[:conditions]), transform: stored_transform(row: row) }.compact
            end

            def effective_rules(synapse:, include_disabled: false, **)
              unless synapse[:relationship_id] && Array(Legion::Data::Models.loaded_models).include?('relationship')
                return unless synapse[:observation_binding].nil?

                return { declared: {}, rules: { attention: synapse[:attention], transform: synapse[:transform] } }
              end

              saved = Legion::Extensions::Synapse::Data::Model::Synapse[synapse[:id]] if synapse[:id] && synapse[:relationship_id]
              state = saved ? saved.values : synapse
              return observer_rules(state: state, include_disabled: include_disabled) unless state[:observation_binding].nil?

              rows = Legion::Data::Model::Relationship.where(id: synapse[:relationship_id], trigger_id: synapse[:source_function_id],
                                                             action_id: synapse[:target_function_id])
              rows = rows.where(active: true) unless include_disabled
              row = rows.first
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

            def enroll_receipt(row:, receipt:, relationship_id:)
              unless row && row.values.except(:created, :updated) == receipt[:row]
                return { success: false, reason: :conflict, relationship_id: relationship_id }
              end

              routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: relationship_id).limit(2).all
              unless compatible_receipt_routes?(routes: routes, row: row)
                return { success: false, reason: :conflicting_route, relationship_id: relationship_id }
              end

              created = routes.empty?
              observed = wrap(relationship: row)
              if invalid_stored_install_receipt?(synapse: observed)
                return { success: false, reason: :invalid_install_receipt, relationship_id: relationship_id }
              end

              value = Legion::JSON.dump(receipt[:binding])
              receipt_value = receipt[:install_receipt] && Legion::JSON.dump(receipt[:install_receipt])
              changed = created || observed[:observation_binding] != value
              changed ||= observed[:install_receipt].nil? && !receipt_value.nil?
              updates = { observation_binding: value }
              updates[:install_receipt] = receipt_value if observed[:install_receipt].nil? && receipt_value
              observed.update(updates) if changed
              { success: true, enrolled: true, created: created, changed: changed, relationship_id: relationship_id, synapse_id: observed.id,
                     source_function_id: row[:trigger_id], target_function_id: row[:action_id] }
            end

            def invalid_stored_install_receipt?(synapse:, **)
              return false unless synapse[:install_receipt]

              install_receipt(synapse: synapse.values).nil?
            end

            def compatible_receipt_routes?(routes:, row:, **)
              routes.size <= 1 && routes.all? do |route|
                route[:origin] == 'explicit' && route[:source_function_id] == row[:trigger_id] && route[:target_function_id] == row[:action_id]
              end
            end

            def legacy_receipt_parts(relationship_id:, receipt:)
              return unless valid_install_receipt_header?(relationship_id: relationship_id, receipt: receipt)

              before, after = legacy_receipt_entry(receipt: receipt)
              return unless valid_legacy_receipt_rows?(relationship_id: relationship_id, chain_id: receipt[:chain_id], before: before, after: after)

              cutoff = review_cutoff(options: after[:options])
              return if cutoff.nil?

              { chain_id: receipt[:chain_id], before: before,
                binding: { chain_id: receipt[:chain_id], definition_digest: receipt[:definition_digest], revision: receipt[:revision], after_task_id: cutoff } }
            end

            def valid_install_receipt_header?(relationship_id:, receipt:)
              return false unless receipt.is_a?(Hash) && receipt.keys.sort == INSTALL_RECEIPT_FIELDS
              return false unless receipt[:success] == true && receipt[:active] == true && receipt[:relationship_ids] == [relationship_id]
              return false unless receipt[:chain_id].is_a?(Integer) && receipt[:chain_id].positive?

              %i[definition_digest revision].all? { |field| binding_digest?(value: receipt[field]) }
            end

            def valid_legacy_restore_request?(relationship_id:, expected_revision:)
              relationship_id.is_a?(Integer) && relationship_id.positive? && binding_digest?(value: expected_revision)
            end

            def legacy_receipt_entry(receipt:)
              adopted = receipt[:adopted_before]
              return unless adopted.is_a?(Array) && adopted.one?

              entry = adopted.first
              return unless entry.is_a?(Hash) && entry.keys.sort == %i[after before]

              entry.values_at(:before, :after)
            end

            def valid_legacy_receipt_rows?(relationship_id:, chain_id:, before:, after:)
              return false unless valid_receipt_row?(value: before) && valid_receipt_row?(value: after)
              return false unless before[:id] == relationship_id && after[:id] == relationship_id
              return false unless valid_legacy_receipt_before?(before: before)
              return false unless valid_installed_receipt_after?(after: after, chain_id: chain_id)

              before.values_at(*PRESERVED_RECEIPT_FIELDS) == after.values_at(*PRESERVED_RECEIPT_FIELDS)
            end

            def valid_receipt_row?(value:)
              value.is_a?(Hash) && value.keys.sort == RELATIONSHIP_RECEIPT_FIELDS.sort
            end

            def valid_legacy_receipt_before?(before:)
              before[:chain_id].nil? && before[:relationship_type] == REVIEW_TYPE && before[:allow_new_chains] == true &&
                before[:active] == false && before[:status] == 'inactive'
            end

            def valid_installed_receipt_after?(after:, chain_id:)
              after[:chain_id] == chain_id && after[:relationship_type] == 'chain' && after[:allow_new_chains] == false &&
                after[:active] == true && after[:status] == 'active'
            end

            def legacy_restore_records(relationship_id:, chain_id:)
              row = Legion::Data::Model::Relationship[relationship_id]
              synapses = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: relationship_id).limit(2).all
              chain = Legion::Data::Model::Chain[chain_id]
              return unless row && synapses.one? && chain
              return unless [row.class.db, synapses.first.class.db].all? { |db| db.equal?(chain.class.db) }
              return unless chain[:name] == REVIEW_NAME && Legion::Data::Model::Chain.where(name: chain[:name]).limit(2).select_map(:id) == [chain.id]

              expected = { relationship_id: relationship_id, origin: 'explicit', status: 'active',
                           source_function_id: row[:trigger_id], target_function_id: row[:action_id] }
              return unless synapses.first.values.slice(*expected.keys) == expected

              { row: row, synapse: synapses.first, chain: chain }
            end

            def restored_legacy_row?(row:, before:)
              return false unless before[:name] == REVIEW_NAME

              expected = before.merge(active: true, status: 'active')
              row.values.slice(*RELATIONSHIP_RECEIPT_FIELDS) == expected
            end

            def restored_chain_snapshot?(chain:, expected_revision:)
              loader = native_workflow_loader
              return false unless loader && chain[:active] == false

              current = loader.status(REVIEW_NAME, chain_id: chain.id)
              expected = { success: true, chain_id: chain.id, active: false, revision: expected_revision, relationships: [] }
              current.slice(*expected.keys) == expected
            end

            def matching_persisted_receipt?(synapse:, receipt:)
              raw = synapse[:install_receipt]
              return true if raw.nil?
              return false unless raw.is_a?(String)

              Legion::JSON.load(raw) == receipt
            end

            def observation_record(synapse:)
              return unless synapse.is_a?(Hash) && synapse[:id].is_a?(Integer)
              return unless (%w[chain relationship function runner extension] - Array(Legion::Data::Models.loaded_models)).empty?

              saved = Legion::Extensions::Synapse::Data::Model::Synapse[synapse[:id]]
              expected = { relationship_id: synapse[:relationship_id], origin: 'explicit', status: 'active' }
              saved if saved && saved.values.slice(*expected.keys) == expected
            end

            def decoded_binding(raw:)
              return unless raw.is_a?(String)

              binding = Legion::JSON.load(raw)
              return unless binding.is_a?(Hash) && binding.keys.sort == %i[after_task_id chain_id definition_digest revision]
              return unless binding[:chain_id].is_a?(Integer) && binding[:chain_id].positive?
              return unless binding[:after_task_id].is_a?(Integer) && !binding[:after_task_id].negative?
              return unless %i[definition_digest revision].all? { |field| binding_digest?(value: binding[field]) }

              binding
            end

            def binding_digest?(value:)
              value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
            end

            def binding_edge(saved:, binding:, include_disabled:)
              edge = Legion::Data::Model::Relationship[saved[:relationship_id]]
              expected = { chain_id: binding[:chain_id], relationship_type: 'chain', allow_new_chains: false,
                           trigger_id: saved[:source_function_id], action_id: saved[:target_function_id] }
              return unless edge && edge.values.slice(*expected.keys) == expected
              return unless include_disabled || (edge[:active] == true && edge[:status] == 'active')

              edge
            end

            def binding_chain(binding:, include_disabled:)
              chain = Legion::Data::Model::Chain[binding[:chain_id]]
              return unless chain && chain[:name].is_a?(String) && !chain[:name].empty?
              return unless include_disabled || chain[:active] == true
              return unless Legion::Data::Model::Chain.where(name: chain[:name]).limit(2).select_map(:id) == [chain[:id]]

              chain
            end

            def binding_endpoints?(edge:)
              source, target = registered_functions(row: edge)
              source && target && target[:remote_invocable] == true && conversion_scope_valid?(row: edge, source: source, target: target)
            end

            def binding_snapshot?(binding:, chain:)
              loader = native_workflow_loader
              return false unless loader

              current = loader.status(chain[:name], chain_id: chain[:id])
              expected = { success: true, chain_id: binding[:chain_id], active: chain[:active], revision: binding[:revision] }
              current.slice(*expected.keys) == expected
            end

            def conversion_records(result:, relationship_id:, chain_id:, include_disabled:)
              row = Legion::Data::Model::Relationship[relationship_id]
              return conversion_failure(result: result, reason: :conflict, conflicts: [:relationship_id]) unless row

              result[:before] = row.values.dup
              routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: relationship_id).limit(2).all
              return conversion_failure(result: result, reason: :conflict, conflicts: [:synapse_id]) unless routes.one?

              route = routes.first
              result[:synapse_id] = route.id
              checked = status(relationship_id: relationship_id, include_disabled: true)
              return conversion_failure(result: result, reason: :conflict, conflicts: [checked[:reason]]) unless checked[:success]

              chain = Legion::Data::Model::Chain[chain_id]
              unless chain && (include_disabled || chain[:active] == true) && Legion::Data::Model::Chain.where(name: chain[:name]).limit(2).one?
                return conversion_failure(result: result, reason: :conflict, conflicts: [:chain_id])
              end
              return conversion_failure(result: result, reason: :conflict, conflicts: [:chain_id]) unless row[:chain_id].nil? || row[:chain_id] == chain_id
              unless chain.class.db.equal?(row.class.db) && route.class.db.equal?(row.class.db)
                return conversion_failure(result: result, reason:    :unavailable,
                                          conflicts: [:shared_data])
              end

              { row: row, route: route, chain: chain }
            end

            def conversion_failure(result:, **fields)
              result.merge!(fields)
              nil
            end

            def project_conversion(result:, row:, route:, chain_id:, include_disabled:)
              source, target = registered_functions(row: row)
              return conversion_failure(result: result, reason: :conflict, conflicts: [:tenant_id]) unless conversion_scope_valid?(row: row, source: source,
                                                                                                                                   target: target)

              effective = effective_rules(synapse: route.values, include_disabled: include_disabled)
              return conversion_failure(result: result, reason: :conflict, conflicts: [:rules]) unless effective

              rules = effective.fetch(:rules)
              condition = rules[:attention]
              condition = Legion::JSON.dump(condition) if condition && !condition.is_a?(String)
              decoded = condition && Legion::JSON.load(condition)
              return conversion_failure(result: result, reason: :conflict, conflicts: [:conditions]) if condition && !decoded.is_a?(Hash)

              transform = conversion_transform(value: rules[:transform])
              return conversion_failure(result: result, reason: :conflict, conflicts: [:transformation]) unless transform

              cutoff = conversion_cutoff(row: row)
              return conversion_failure(result: result, reason: :conflict, conflicts: [:after_task_id]) if cutoff.nil?

              result[:after_task_id] = cutoff
              result[:provenance] = %i[attention transform].to_h do |field|
                origin = if effective[:declared].key?(field)
                           :declared
                         elsif rules[field] && learned_override?(synapse: route.values, field: field)
                           :mutation
                         else
                           :absent
                         end
                [field, origin]
              end
              result[:after] = row.values.merge(chain_id: chain_id, relationship_type: 'chain', allow_new_chains: false,
                                                conditions: condition, transformation: transform[:transformation], engine: transform[:engine])
              result[:after]
            end

            def preview_conversion(result:, definition:, expected_revision:)
              loader = native_workflow_loader
              return result.merge(reason: :unavailable, loader_preview: { success: false, error: :loader_unavailable }) unless loader

              require 'legion/workflow/manifest'
              preview = loader.preview(manifest: Legion::Workflow::Manifest.new(definition: definition),
                                       expected_revision: expected_revision, activate: false)
              result[:loader_preview] = preview
              result[:definition_digest], result[:prior_revision] = preview.values_at(:definition_digest, :prior_revision)
              return result.merge(success: true) if preview[:success] == true

              result.merge(reason: :conflict, conflicts: [preview[:error] || :definition])
            end

            def observer_rules(state:, include_disabled:)
              return unless observation_binding(synapse: state, include_disabled: include_disabled)

              declared = declared_rules(synapse: state, include_disabled: include_disabled)
              return unless declared

              { declared: declared, rules: { attention: declared[:attention], transform: declared[:transform] } }
            end

            def validated_install_receipt(relationship_id:, receipt:)
              failure = { success: false, reason: :unverified_binding, relationship_id: relationship_id }
              return failure unless install_receipt_shape?(relationship_id: relationship_id, receipt: receipt)
              return failure unless Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:observation_binding)
              return failure unless Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:install_receipt)
              return failure unless Array(Legion::Data::Models.loaded_models).include?('chain')

              records = install_receipt_records(relationship_id: relationship_id, receipt: receipt)
              return failure unless records

              row, chain = records.values_at(:row, :chain)
              return failure unless binding_endpoints?(edge: row) && binding_snapshot?(binding: receipt, chain: chain)

              cutoff = conversion_cutoff(row: row)
              return failure if cutoff.nil?

              { success: true, row: row.values.except(:created, :updated), install_receipt: receipt,
                binding: { chain_id: chain.id, definition_digest: receipt[:definition_digest], revision: receipt[:revision], after_task_id: cutoff } }
            rescue Legion::JSON::ParseError, Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :validate_install_receipt, relationship_id: relationship_id)
              failure
            end

            def native_workflow_loader
              return unless defined?(Legion::Workflow::Loader) || Gem.loaded_specs.key?('legionio')

              require 'legion/workflow/loader'
              methods = Legion::Workflow::Loader.public_instance_methods
              return unless %i[preview status install update_relationship].all? { |name| methods.include?(name) }

              Legion::Workflow::Loader.new
            end

            def conversion_scope_valid?(row:, source:, target:)
              return false unless source && target

              tenant = Legion::Settings.dig(:data, :tenant_id)
              return false unless tenant.nil? || (tenant.is_a?(String) && !tenant.strip.empty?)

              options = conversion_options(row: row)
              return false unless options
              return false if options.key?(:tenant_id) && options[:tenant_id] != tenant

              allowed = [nil, tenant]
              [source, target].all? do |endpoint|
                function = Legion::Data::Model::Function[endpoint[:id]]
                runner = function && Legion::Data::Model::Runner[function[:runner_id]]
                extension = runner && Legion::Data::Model::Extension[runner[:extension_id]]
                records = [function, runner, extension]
                records.compact.size == 3 && records.all? { |entry| allowed.include?(entry.values[:tenant_id]) }
              end
            end

            def conversion_options(row:)
              value = row[:options]
              return {} if value.nil?

              decoded = value.is_a?(String) ? Legion::JSON.load(value) : value
              decoded if decoded.is_a?(Hash)
            end

            def conversion_cutoff(row:)
              options = conversion_options(row: row)
              return unless options

              value = options.fetch(:after_task_id, 0)
              value if value.is_a?(Integer) && !value.negative?
            end

            def conversion_transform(value:)
              return { transformation: nil, engine: nil } if value.nil?

              transform = value.is_a?(String) ? Legion::JSON.load(value) : value
              return unless transform.is_a?(Hash) && (transform.key?(:template) || transform.key?(:transformation))
              return unless (transform.keys - %i[template transformation engine]).empty?
              return if transform.key?(:template) && transform.key?(:transformation) && transform[:template] != transform[:transformation]

              engine = transform[:engine]
              return unless engine.is_a?(String) || engine.is_a?(Symbol)
              return if engine.to_s == 'llm'

              { transformation: transform.key?(:template) ? transform[:template] : transform[:transformation], engine: engine.to_s }
            end

            def conversion_endpoint(function_id:)
              function = Legion::Data::Model::Function[function_id]
              runner = function && Legion::Data::Model::Runner[function[:runner_id]]
              extension = runner && Legion::Data::Model::Extension[runner[:extension_id]]
              return unless function && runner && extension
              return unless [function[:name], runner[:name], extension[:name]].all? { |name| name.is_a?(String) && !name.empty? }

              { extension: extension[:name], runner: runner[:name], function: function[:name], function_id: function[:id] }
            end

            def conversion_definition(chain:, selected:, scope_kind: nil)
              rows = Legion::Data::Model::Relationship.where(chain_id: chain[:id]).order(:id).all.map(&:values)
              rows.reject! { |row| row[:id] == selected[:id] }
              rows << selected
              relationships = rows.sort_by { |row| row[:id] }.map do |row|
                trigger, action = row.values_at(:trigger_id, :action_id).map { |id| conversion_endpoint(function_id: id) }
                next unless trigger && action

                options = conversion_options(row: row)
                next unless options

                row.slice(:name, :conditions, :transformation, :engine, :delay, :allow_new_chains, :active, :status, :relationship_type, :debug)
                   .merge(relationship_id: row[:id], trigger: trigger, action: action, options: options)
              end
              return if relationships.any?(&:nil?)

              options = conversion_options(row: selected)
              return unless options

              scope = options.slice(:tenant_id, :scope, :scope_kind, :scope_ref)
              return if scope_kind && scope.fetch(:scope_kind, scope_kind) != scope_kind

              scope[:scope_kind] = scope_kind if scope_kind
              { name: chain[:name], version: '1', description: 'Optional observations of existing workflow relationships', requires: [], settings: {},
                chain_id: chain[:id], active: false, relationships: relationships }.merge(scope)
            end

            def install_receipt_shape?(relationship_id:, receipt:)
              return false unless receipt.is_a?(Hash) && receipt[:success] == true && receipt[:relationship_ids].is_a?(Array)
              return false unless receipt[:relationship_ids].include?(relationship_id) && receipt[:chain_id].is_a?(Integer) && receipt[:chain_id].positive?
              return false unless receipt[:adopted_before].is_a?(Array) && receipt[:adopted_before].one?

              %i[definition_digest revision].all? { |field| binding_digest?(value: receipt[field]) }
            end

            def install_receipt_records(relationship_id:, receipt:)
              row = Legion::Data::Model::Relationship[relationship_id]
              chain = Legion::Data::Model::Chain[receipt[:chain_id]]
              expected = { chain_id: receipt[:chain_id], relationship_type: 'chain', allow_new_chains: false }
              return unless row && chain && row.values.slice(*expected.keys) == expected && chain[:active] == receipt[:active]
              return unless [chain.class.db, Legion::Extensions::Synapse::Data::Model::Synapse.db].all? { |db| db.equal?(row.class.db) }

              { row: row, chain: chain }
            end

            def inspected_binding(routes:, include_disabled:)
              return unless routes.one? && !routes.first.values[:observation_binding].nil?

              observation_binding(synapse: routes.first.values, include_disabled: include_disabled) || false
            end

            def review_endpoints?(source:, target:)
              source[:remote_invocable] == false &&
                source.values_at(:extension, :namespace, :name) == ['agentic_executive', REVIEW_SOURCE, 'advance'] &&
                target.values_at(:extension, :namespace, :name) == ['synapse', REVIEW_TARGET, REVIEW_FUNCTION]
            end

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

              routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: row.id).limit(2).all
              review = review_destination?(row: row, target: target)
              return { success: false, reason: :conflicting_route } unless compatible_routes?(routes: routes, row: row, review: review)

              binding = inspected_binding(routes: routes, include_disabled: include_disabled)
              return { success: false, reason: :unverified_binding } if binding == false

              cutoff = inspection_cutoff(row: row, review: review, binding: binding)
              if review && !review_edge?(row: row, source: source, target: target, cutoff: cutoff, binding: binding)
                return { success: false, reason: :invalid_review }
              end

              result = { success: true, enrolled: routes.one?, synapse_id: routes.first&.id, source_function_id: source[:id], target_function_id: target[:id] }
              result[:after_task_id] = cutoff if review && row[:options]
              result
            end

            def registered_functions(row:)
              ids = row.values.values_at(:trigger_id, :action_id)
              matches = active_functions.where(Sequel[:functions][:id] => ids).to_hash(:id)
              matches.values_at(*ids)
            end

            def inspection_cutoff(row:, review:, binding:)
              return unless review

              binding ? binding[:after_task_id] : review_cutoff(options: row[:options])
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

            def review_edge?(row:, source:, target:, cutoff:, binding: nil)
              return false if cutoff.nil?
              return false unless row[:name] == REVIEW_NAME && review_endpoints?(source: source, target: target)
              return false unless ready_condition?(value: row[:conditions])

              controls = { delay: 0, transformation: nil, engine: nil }
              if binding
                controls[:relationship_type] = 'chain'
              else
                return false if row[:active] && row[:status] != 'active'
                return false if row[:chain_id] || row[:debug]

                controls[:relationship_type] = REVIEW_TYPE
                controls[:allow_new_chains] = true
              end
              row.values.values_at(*controls.keys) == controls.values
            end

            def compatible_routes?(routes:, row:, review:)
              return true if routes.empty?
              return false unless routes.one?

              route = routes.first
              return false unless route.source_function_id == row[:trigger_id] && route.target_function_id == row[:action_id]
              return false unless route.origin == 'explicit' && route.status == 'active'

              !review || !route.values[:observation_binding].nil? || (route.transform.nil? && ready_condition?(value: route.attention))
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
