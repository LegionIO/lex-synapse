# frozen_string_literal: true

require 'legion/json'
require 'legion/logging/helper'
require 'sequel'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/helpers/relationship_wrapper'

module Legion
  module Extensions
    module Synapse
      module Workflow
        # Own the review policy. The native Loader alone changes the graph;
        # observation bindings retain its actual committed receipts.
        class GaiaReview
          include Legion::Logging::Helper

          class Conflict < StandardError; end

          NAME = 'gaia.workflow.review'
          TYPE = 'synapse_review'
          SOURCE = 'Legion::Extensions::Agentic::Executive::Runners::Goals'
          TARGET = 'Legion::Extensions::Synapse::Runners::GaiaReport'
          READY = { all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }.freeze].freeze }.freeze
          REVIEW_ROUTES = { 'synapse' => 'synapse.gaia_report', 'lex.synapse' => 'lex.synapse.runners.gaia_report' }.freeze

          def initialize(mode:, dry_run: false, **)
            raise ArgumentError, 'Invalid workflow operation' unless %i[status history enable disable restore].include?(mode)

            @mode = mode
            @dry_run = dry_run
            @write = !dry_run && %i[enable disable restore].include?(mode)
          end

          def call(expected_revision: nil, chain_id: nil, relationship_ids: [], install_receipt: nil, scope_kind: nil, **)
            validate_selection!(chain_id: chain_id, relationship_ids: relationship_ids, scope_kind: scope_kind)

            client = synapse_client
            tenant = configured_tenant
            db = Legion::Data::Model::Relationship.db
            unless Legion::Extensions::Synapse::Data::Model::Synapse.db.equal?(db)
              raise Conflict, 'The Synapse route and workflow relationship must share one database'
            end

            source = function_id(extension: 'agentic_executive', namespace: SOURCE, name: 'advance', remote: false, tenant: tenant)
            target = function_id(extension: 'synapse', namespace: TARGET, name: 'review_workflow', remote: true, tenant: tenant)
            row = existing_relationship(source: source, target: target)
            if @mode == :restore
              raise Conflict, 'Legacy binding restore does not accept chain or relationship selections' unless chain_id.nil? && relationship_ids.empty?

              return restore_legacy_binding(row: row, receipt: install_receipt, expected_revision: expected_revision)
            end
            result = reconcile(source: source, target: target, row: row, client: client)
            if @write && (result[:action] != :unchanged || chain_id)
              return apply_change(result: result, row: row, client: client,
                                  chain_id: chain_id, expected_revision: expected_revision, relationship_ids: relationship_ids, scope_kind: scope_kind)
            end
            if %i[status history].include?(@mode) && result[:status] == :enabled
              result[:eligible_workflow_count] = eligible_workflow_count(tenant: tenant, review_action: target)
            end
            result = history(result: result, client: client, tenant: tenant) if @mode == :history
            conversion_result(result: result, row: row, source: source, target: target, chain_id: chain_id,
                              relationship_ids: relationship_ids, expected_revision: expected_revision, scope_kind: scope_kind)
          end

          private

          def synapse_client
            Legion::Extensions::Synapse::Client.new
          end

          def restore_legacy_binding(row:, receipt:, expected_revision:)
            raise Conflict, 'The existing GAIA review relationship is required for legacy binding restore' unless row
            raise Conflict, 'An exact Loader install receipt is required for legacy binding restore' unless receipt.is_a?(Hash)
            raise Conflict, 'The restored native Loader revision is required for legacy binding restore' unless binding_digest?(value: expected_revision)

            result = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.restore_legacy_binding(
              relationship_id: row.id, receipt: receipt, expected_revision: expected_revision, dry_run: @dry_run
            )
            status = if result[:success]
                       @dry_run ? :proposed : :legacy_restored
                     else
                       :ineligible
                     end
            result.merge(name: NAME, status: status, action: :restore, dry_run: @dry_run)
          end

          def function_id(extension:, namespace:, name:, tenant:, **options)
            remote = options[:remote]
            functions = Sequel[:functions]
            runners = Sequel[:runners]
            extensions = Sequel[:extensions]
            query = Legion::Data::Model::Function
                    .join(:runners, id: functions[:runner_id])
                    .join(:extensions, id: runners[:extension_id])
                    .where(runners[:namespace] => namespace, functions[:name] => name)
                    .select(functions[:id], functions[:active], functions[:remote_invocable], runners[:active].as(:runner_active),
                            functions[:tenant_id], runners[:tenant_id].as(:runner_tenant_id), extensions[:tenant_id].as(:extension_tenant_id),
                            runners[:queue], runners[:routing_key], extensions[:exchange], extensions[:name].as(:extension),
                            extensions[:active].as(:extension_active), extensions[:namespace].as(:extension_namespace))
            matches = query.naked.limit(2).all
            label = "#{namespace}##{name}"
            raise Conflict, "Expected exactly one registered #{label}" unless matches.one?

            function = matches.first
            unless function[:extension] == extension && function[:extension_namespace] == namespace.partition('::Runners::').first
              raise Conflict, "Unexpected extension for #{label}"
            end

            scopes = function.values_at(:tenant_id, :runner_tenant_id, :extension_tenant_id).compact
            raise Conflict, "Different tenant for #{label}" unless scopes.all?(tenant)

            return function[:id] if @mode == :disable

            raise Conflict, "Inactive registration for #{label}" unless function.values_at(:active, :runner_active, :extension_active).all?
            if !remote.nil? && function[:remote_invocable] != remote
              raise Conflict, "Expected #{label} to be #{remote ? 'remotely callable' : 'local only'}"
            end

            verify_review_route(function: function, label: label) if remote

            function[:id]
          end

          def verify_review_route(function:, label:, **)
            exchange = function[:exchange]
            prefix = function[:routing_key]
            if exchange.to_s.strip.empty? || (prefix.to_s.strip.empty? && function[:queue].to_s.strip.empty?)
              raise Conflict,
                    "Missing transport route for #{label}"
            end

            # Tasker falls back to exchange.queue only when the registered prefix is blank.
            prefix = "#{exchange}.#{function[:queue]}" if prefix.to_s.strip.empty?
            raise Conflict, "Unexpected Synapse review route for #{label}" unless REVIEW_ROUTES[exchange] == prefix
          end

          def existing_relationship(source:, target:)
            rows = Legion::Data::Model::Relationship.where(name: NAME).or(trigger_id: source, action_id: target).limit(2).all
            return if rows.empty?

            row = rows.first
            raise Conflict, 'A different or duplicate relationship owns the GAIA review name or endpoints' unless rows.one?

            Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: row.id).limit(2).all
            bound = row[:relationship_type] == 'chain'
            expected = relationship_attributes(source: source, target: target)
            expected = expected.merge(relationship_type: 'chain', chain_id: row[:chain_id], allow_new_chains: false) if bound
            unless expected.all? { |key, value| row[key] == value } && row[:conditions] && Legion::JSON.load(row[:conditions]) == READY
              raise Conflict, 'The existing GAIA review relationship has a different definition'
            end
            raise Conflict, 'The review relationship has no native chain identity' if bound && (!row[:chain_id].is_a?(Integer) || !row[:chain_id].positive?)

            row
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :validate_review_definition)
            raise Conflict, 'The GAIA review relationship has invalid conditions', cause: nil
          end

          def relationship_attributes(source:, target:)
            {
              name: NAME, relationship_type: TYPE, trigger_id: source, action_id: target, allow_new_chains: true,
              delay: 0, transformation: nil, engine: nil, chain_id: nil, debug: false
            }
          end

          def activation_boundary(row:)
            return unless row && row[:options]

            metadata = Legion::JSON.load(row[:options])
            return if row[:relationship_type] == 'chain' && metadata.is_a?(Hash) && !metadata.key?(:after_task_id)

            keys_valid = metadata.is_a?(Hash) && (row[:relationship_type] == 'chain' || metadata.keys == [:after_task_id])
            unless keys_valid && metadata[:after_task_id].is_a?(Integer) && !metadata[:after_task_id].negative?
              raise Conflict, 'Invalid GAIA review activation boundary'
            end

            metadata[:after_task_id]
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :validate_review_boundary)
            raise Conflict, 'Invalid GAIA review activation boundary', cause: nil
          end

          def binding_digest?(value:)
            value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
          end

          def reconcile(source:, target:, row:, client:)
            route_status = client.relationship_status(relationship_id: row.id, include_disabled: true) if row
            if route_status && route_status[:success] != true && !(@write || (@dry_run && @mode == :enable))
              raise Conflict, "Cannot validate the Synapse route (#{route_status[:reason]})"
            end

            action = requested_change(row: row, enrolled: route_status&.dig(:enrolled))
            if row
              route = route_record(row: row)
              wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper
              binding = wrapper.observation_binding(synapse: route, include_disabled: true)
              install_receipt = wrapper.install_receipt(synapse: route)
            end
            {
              success: true, name: NAME, status: workflow_status(row: row, route: route_status), action: action, changed: false, dry_run: @dry_run,
              trigger_id: source, action_id: target, relationship_id: row&.id, synapse_id: route_status&.dig(:synapse_id),
              after_task_id: binding ? binding[:after_task_id] : activation_boundary(row: row), chain_id: row&.[](:chain_id),
              definition_digest: binding&.[](:definition_digest), prior_revision: binding&.[](:revision),
              scope_kind: Legion::Extensions::Synapse::Helpers::RelationshipWrapper.owner_scope_kind(options: row&.[](:options)),
              install_receipt: install_receipt, install_receipt_available: !install_receipt.nil?, conflicts: []
            }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_review_scope)
            raise Conflict, 'The review relationship options are invalid', cause: nil
          end

          def apply_change(result:, row:, client:, chain_id:, expected_revision:, relationship_ids:, scope_kind: nil)
            return result if @mode == :disable && (!row || !row[:active])

            source, target = result.values_at(:trigger_id, :action_id)
            unless relationship_ids.empty? || (row && relationship_ids.uniq == [row.id])
              raise Conflict, 'Selected relationship IDs do not match the existing review edge'
            end
            if @mode == :enable && !Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:observation_binding)
              raise Conflict, 'The Synapse observation binding migration is unavailable'
            end
            if @mode == :enable && !Legion::Extensions::Synapse::Data::Model::Synapse.columns.include?(:install_receipt)
              raise Conflict, 'The Synapse install receipt migration is unavailable'
            end

            loader = workflow_loader
            if @mode == :disable
              apply_disable(result: result, row: row, client: client, source: source, target: target, loader: loader, expected_revision: expected_revision)
            else
              apply_enable(result: result, row: row, client: client, loader: loader,
                           chain_id: chain_id, expected_revision: expected_revision, scope_kind: scope_kind)
            end
          end

          def validate_selection!(chain_id:, relationship_ids:, scope_kind: nil)
            unless relationship_ids.is_a?(Array) && relationship_ids.all? { |id| id.is_a?(Integer) && id.positive? }
              raise ArgumentError, 'relationship_ids must contain positive integers'
            end
            raise ArgumentError, 'chain_id must be a positive integer' unless chain_id.nil? || (chain_id.is_a?(Integer) && chain_id.positive?)
            unless Legion::Extensions::Synapse::Helpers::RelationshipWrapper.valid_scope_kind?(value: scope_kind)
              raise Conflict, 'scope_kind must be a nonempty string of at most 512 bytes'
            end
            return unless scope_kind && (@mode != :enable || chain_id.nil?)

            raise Conflict, 'scope_kind requires an explicit enable or preview with its selected chain'
          end

          def conversion_result(result:, row:, source:, target:, chain_id:, relationship_ids:, expected_revision:, scope_kind: nil)
            return result unless chain_id || !relationship_ids.empty?
            raise Conflict, 'Choose the existing target chain for a conversion preview' unless chain_id
            raise Conflict, 'Selected relationship IDs do not identify an existing review edge' if !row && !relationship_ids.empty?
            unless row
              return creation_preview(result: result, source: source, target: target, chain_id: chain_id, expected_revision: expected_revision,
                                      scope_kind: scope_kind)
            end
            unless relationship_ids.empty? || relationship_ids.uniq == [row.id]
              raise Conflict, 'The selected relationship IDs do not identify the existing GAIA review edge'
            end

            preview = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.conversion(
              relationship_id: row.id, chain_id: chain_id, expected_revision: expected_revision, include_disabled: @mode == :enable, scope_kind: scope_kind
            )
            fields = preview.slice(:chain_id, :definition_digest, :prior_revision, :conflicts)
            fields[:conversion] = preview
            return result.merge(fields) unless @mode == :enable

            result.merge(fields, success: preview[:success], status: preview[:success] ? :proposed : :ineligible,
                         action: :convert, changed: false, dry_run: @dry_run)
          end

          def creation_preview(result:, source:, target:, chain_id:, expected_revision:, scope_kind: nil)
            loader = workflow_loader
            chain = Legion::Data::Model::Chain[chain_id]
            raise Conflict, 'The selected native chain is unavailable' unless chain

            current = loader.status(chain[:name], chain_id: chain.id)
            return result.merge(success: false, error: current[:error], conflicts: [current[:error]]) unless current[:success]

            cutoff = Legion::Data::Model::Task.where(function_id: source).max(:id) || 0
            definition = workflow_definition(row: nil, chain: chain, source: source, target: target, cutoff: cutoff, scope_kind: scope_kind)
            preview = loader.preview(manifest: Legion::Workflow::Manifest.new(definition: definition),
                                     expected_revision: expected_revision || current[:revision], activate: true)
            details = { definition: definition, loader_preview: preview, chain_id: chain.id, definition_digest: preview[:definition_digest],
                        prior_revision: preview[:prior_revision], conflicts: preview[:success] ? [] : [preview[:error]] }
            return result.merge(details) unless @mode == :enable

            result.merge(details, success: preview[:success], status: preview[:success] ? :proposed : :ineligible, action: :create, changed: false)
          end

          def apply_disable(result:, row:, client:, source:, target:, loader:, expected_revision:)
            binding = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.observation_binding(synapse: route_record(row: row), include_disabled: true)
            revision = expected_revision || binding&.[](:revision)
            raise Conflict, 'The native stored revision is required for this relationship update' unless revision

            receipt = loader.update_relationship(relationship_id: row.id, attributes: { active: false, status: 'inactive' }, expected_revision: revision)
            return result.merge(success: false, error: receipt[:error], conflicts: [receipt[:error]], receipt: receipt) unless receipt[:success]

            if binding
              saved = Legion::Extensions::Synapse::Data::Model::Synapse.first(relationship_id: row.id)
              original = saved[:observation_binding]
              updated = binding.merge(revision: receipt[:revision])
              changed = saved.class.where(id: saved.id, observation_binding: original).update(observation_binding: Legion::JSON.dump(updated))
              return result.merge(success: false, changed: true, error: :binding_reconciliation_required, receipt: receipt) if changed.zero?
            end
            current = Legion::Data::Model::Relationship[row.id]
            reconcile(source: source, target: target, row: current, client: client).merge(changed: true, action: :disable, prior_revision: revision,
                                                                                          receipt: receipt)
          end

          def apply_enable(result:, row:, client:, loader:, chain_id:, expected_revision:, scope_kind: nil)
            target_chain = chain_id || row&.[](:chain_id)
            raise Conflict, 'Select the existing native target chain for review' unless target_chain.is_a?(Integer) && target_chain.positive?

            chain = Legion::Data::Model::Chain[target_chain]
            raise Conflict, 'The selected native chain is unavailable' unless chain

            current = loader.status(chain[:name], chain_id: chain.id)
            return result.merge(success: false, error: current[:error], conflicts: [current[:error]]) unless current[:success]

            source, target = result.values_at(:trigger_id, :action_id)
            revision = expected_revision || current[:revision]
            previous = row && activation_boundary(row: row)
            cutoff = previous || 0
            cutoff = [cutoff, Legion::Data::Model::Task.where(function_id: source).max(:id) || 0].max if %i[create enable enroll].include?(result[:action])
            definition = workflow_definition(row: row, chain: chain, source: source, target: target, cutoff: cutoff, scope_kind: scope_kind)
            manifest = Legion::Workflow::Manifest.new(definition: definition)
            preview = loader.preview(manifest: manifest, expected_revision: revision, activate: true)
            unless preview[:success]
              return result.merge(success: false, status: :ineligible, changed: false, error: preview[:error], conflicts: [preview[:error]],
                                  before: row&.values, definition: definition, loader_preview: preview)
            end
            receipt = loader.install(manifest, expected_revision: revision, activate: true)
            return result.merge(success: false, error: receipt[:error], conflicts: [receipt[:error]], receipt: receipt) unless receipt[:success]

            finish_install(result: result, row: row, client: client, source: source, target: target, receipt: receipt, preview: preview)
          end

          def finish_install(result:, row:, client:, source:, target:, receipt:, preview:)
            rows = Legion::Data::Model::Relationship.where(chain_id: receipt[:chain_id], name: NAME, trigger_id: source, action_id: target).limit(2).all
            unless rows.one? && receipt[:relationship_ids].include?(rows.first.id) && (!row || rows.first.id == row.id)
              return result.merge(success: false, changed: true, error: :receipt_identity_conflict, receipt: receipt)
            end

            current_row = rows.first
            enrolled = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.enroll(relationship_id: current_row.id, install_receipt: receipt)
            unless enrolled[:success]
              return result.merge(success: false, changed: true, error: :binding_reconciliation_required, conflicts: [enrolled[:reason]], receipt: receipt)
            end

            changed = receipt[:revision] != preview[:prior_revision] || enrolled[:changed]
            action = if changed
                       result[:action] == :unchanged ? :convert : result[:action]
                     else
                       :unchanged
                     end
            reconcile(source: source, target: target, row: current_row, client: client).merge(changed: changed, action: action,
                                                                                              prior_revision: preview[:prior_revision], receipt: receipt)
          end

          def workflow_loader
            raise Conflict, 'The native workflow Loader is unavailable' unless defined?(Legion::Workflow::Loader) || Gem.loaded_specs.key?('legionio')

            require 'legion/workflow/manifest'
            require 'legion/workflow/loader'
            operations = Legion::Workflow::Loader.public_instance_methods
            unless %i[preview install status update_relationship].all? { |name| operations.include?(name) }
              raise Conflict, 'The native workflow reconciliation APIs are unavailable'
            end

            Legion::Workflow::Loader.new
          end

          def workflow_definition(row:, chain:, source:, target:, cutoff:, scope_kind: nil)
            options = row && row[:options] ? Legion::JSON.load(row[:options]) : {}
            raise Conflict, 'The review relationship options are not an object' unless options.is_a?(Hash)

            selected = (row ? row.values : relationship_attributes(source: source, target: target)).merge(
              chain_id: chain.id, relationship_type: 'chain', allow_new_chains: false, active: true, status: 'active',
              conditions: row ? row[:conditions] : Legion::JSON.dump(READY), options: options.merge(after_task_id: cutoff)
            )
            rows = Legion::Data::Model::Relationship.where(chain_id: chain.id).order(:id).all.map(&:values)
            rows.reject! { |entry| row && entry[:id] == row.id }
            rows << selected
            relationships = rows.map { |entry| manifest_relationship(row: entry) }
            definition = { name: chain[:name], version: '1', description: 'Review the ready Executive workflow', requires: [], settings: {},
                           chain_id: chain.id, active: true, relationships: relationships }
            tenant = configured_tenant
            definition[:tenant_id] = tenant unless tenant.nil?
            if scope_kind
              if options.key?(:scope_kind) && options[:scope_kind] != scope_kind
                raise Conflict, 'The selected scope_kind conflicts with the retained owner scope'
              end

              definition[:scope_kind] = scope_kind
            end
            definition
          end

          def manifest_relationship(row:)
            options = row[:options].is_a?(String) ? Legion::JSON.load(row[:options]) : (row[:options] || {})
            raise Conflict, 'An existing relationship has invalid options' unless options.is_a?(Hash)

            definition = row.slice(:name, :conditions, :transformation, :engine, :delay, :allow_new_chains, :active, :status, :relationship_type, :debug)
                            .merge(trigger: endpoint_reference(function_id: row[:trigger_id]),
                                   action: endpoint_reference(function_id: row[:action_id]), options: options)
            definition[:relationship_id] = row[:id] if row[:id]
            definition
          end

          def endpoint_reference(function_id:)
            function = Legion::Data::Model::Function[function_id]
            runner = function && Legion::Data::Model::Runner[function[:runner_id]]
            extension = runner && Legion::Data::Model::Extension[runner[:extension_id]]
            unless function && runner && extension && [function[:name], runner[:name], extension[:name]].all? { |name| name.is_a?(String) && !name.empty? }
              raise Conflict, 'An existing workflow endpoint cannot be resolved by its native registration'
            end

            { extension: extension[:name], runner: runner[:name], function: function[:name], function_id: function.id }
          end

          def route_record(row:)
            Legion::Extensions::Synapse::Data::Model::Synapse.first(relationship_id: row.id)&.values || {}
          end

          def requested_change(row:, enrolled:)
            return :unchanged if %i[status history].include?(@mode)
            return row && row[:active] ? :disable : :unchanged if @mode == :disable
            return :create unless row
            return :enable unless row[:active]

            enrolled ? :unchanged : :enroll
          end

          def workflow_status(row:, route:)
            return :absent unless row
            return :disabled unless row[:active]

            route && !route[:synapse_id] ? :unenrolled : :enabled
          end

          def configured_tenant
            tenant = Legion::Settings[:data][:tenant_id]
            return tenant if tenant.nil? || (tenant.is_a?(String) && !tenant.strip.empty?)

            raise Conflict, 'Configure a nonempty data.tenant_id or leave it unset'
          end

          # Count potential inputs independently of recorded deliveries. A
          # second wrapper, even an inactive one, makes enrollment ambiguous.
          def eligible_workflow_count(tenant:, review_action:)
            active = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.active_functions
            %i[extensions runners functions].each do |table|
              scope = Sequel[table][:tenant_id]
              active = active.where(Sequel.|({ scope => nil }, { scope => tenant }))
            end

            model = Legion::Extensions::Synapse::Data::Model::Synapse
            routes = Sequel[:synapses]
            edges = Sequel[:relationships]
            sibling = model.from(Sequel.as(:synapses, :other)).where(Sequel[:other][:relationship_id] => routes[:relationship_id])
                           .exclude(Sequel[:other][:id] => routes[:id]).select(1)
            model.join(:relationships, id: routes[:relationship_id])
                 .join(active.as(:source), id: routes[:source_function_id])
                 .join(active.as(:target), id: routes[:target_function_id])
                 .where(routes[:status] => 'active', routes[:origin] => 'explicit', edges[:active] => true,
                        edges[:trigger_id] => routes[:source_function_id], edges[:action_id] => routes[:target_function_id],
                        Sequel[:target][:remote_invocable] => true)
                 .where(Sequel.|({ edges[:allow_new_chains] => true }, Sequel.~(edges[:chain_id] => nil)))
                 .where(Sequel.|({ edges[:name] => nil }, Sequel.~(edges[:name] => NAME)))
                 .exclude(edges[:relationship_type] => TYPE)
                 .exclude(routes[:source_function_id] => review_action)
                 .exclude(routes[:target_function_id] => review_action)
                 .exclude(sibling.exists).count
          end

          def history(result:, client:, tenant:)
            # The activation boundary is catalog-wide. A history read may expose
            # only review tasks verified for this host's configured tenant.
            summary = result.slice(:success, :name, :status, :relationship_id, :synapse_id, :changed, :eligible_workflow_count,
                                   :chain_id, :definition_digest, :prior_revision, :scope_kind, :install_receipt, :install_receipt_available, :conflicts)
            unless result[:status] == :enabled
              evidence = result[:status] == :disabled ? :disabled : :not_enrolled
              return summary.merge(evidence: evidence, review_count: 0, challenge_count: 0, reviews: [], challenges: [])
            end

            report = verified_history(client: client, tenant: tenant)
            reviews = report.fetch(:reviews).map { |row| row.slice(:task_id, :measured, :check_count, :recovery_count) }
            ids = reviews.map { |row| row.fetch(:task_id) }
            challenges = (report.fetch(:checks) + report.fetch(:recoveries)).filter_map do |row|
              next unless ids.include?(row[:review_task_id]) && row[:challenge_id] && row[:challenge_verdict]

              row.slice(:review_task_id, :synapse_id, :relationship_id, :proposal_id, :challenge_id)
                 .merge(verdict: row[:challenge_verdict], grade: row[:challenge_outcome], **delivery_outcomes(row: row))
            end
            challenges.uniq! { |row| row[:challenge_id] }
            evidence = reviews.any? { |row| row[:measured] } ? :verified : :no_evidence
            summary.merge(evidence: evidence, review_count: reviews.size, challenge_count: challenges.size, reviews: reviews, challenges: challenges)
          end

          # Synapse 0.4.52 can identify the delivery that graded a prediction.
          # A historical grade or a later recovery cannot supply a missing observation.
          def delivery_outcomes(row:, **)
            predicted, observed, grade = row.values_at(:predicted_outcome, :observed_outcome, :challenge_outcome)
            return {} unless row[:proposal_id] && %w[failed success].include?(predicted)
            return {} unless grade.nil? || %w[correct incorrect].include?(grade)
            return {} unless observed.nil? || %w[failed success].include?(observed)
            return {} if observed && grade != (observed == predicted ? 'correct' : 'incorrect')

            row.slice(:predicted_outcome, :observed_outcome).compact
          end

          def verified_history(client:, tenant:)
            report = client.workflow_reviews(tenant_id: tenant, include_reviews: true)
            raise Conflict, 'Synapse workflow history is unavailable' unless report[:success] && report[:reviews].is_a?(Array)

            report
          end
        end
      end
    end
  end
end
