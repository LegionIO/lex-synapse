# frozen_string_literal: true

require 'digest/sha2'
require 'legion/data/model'
require 'legion/json/helper'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        # This relationship measures a registered evaluator. Changes to its
        # destination or input would change what successive outcomes measure.
        module TechnicalCanary
          extend Legion::JSON::Helper
          extend Legion::Logging::Helper

          NAME = 'github.technical.eval'
          TYPE = 'technical_canary'
          SOURCE = 'Legion::Extensions::Github::Runners::TechnicalEvents'
          TARGET = 'Legion::Extensions::Eval::Canary::Runners::Technical'

          class << self
            def route?(synapse:, **)
              return false unless synapse[:relationship_id] &&
                                  %w[relationship task].all? { |name| Array(Legion::Data::Models.loaded_models).include?(name) }

              Legion::Data::Model::Relationship.where(id: synapse[:relationship_id])
                                               .where(Sequel.|({ relationship_type: TYPE }, { name: NAME })).any?
            end

            def valid?(row:, source:, target:, include_disabled: false, **)
              return false unless row[:name] == NAME && canary_endpoints?(source: source, target: target)
              return bound_canary?(row: row, include_disabled: include_disabled) if row[:relationship_type] == 'chain'
              return false unless row[:relationship_type] == TYPE
              return false if row[:active] && row[:status] != 'active'
              return false unless row[:allow_new_chains] && row[:delay].zero?

              !row[:debug] && row.values_at(:conditions, :transformation, :engine, :options, :chain_id).all?(&:nil?)
            end

            # The event and tenant come from the committed collector task. A
            # new poll gets a different parent ID, but cannot own the event twice.
            def evaluation_key(synapse:, task_key:, payload:, **)
              return unless task_key.is_a?(String)
              return unless task_key.match?(/\Atask:[1-9]\d*:relationship:#{synapse[:relationship_id]}:child:0\z/)

              status = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.status(relationship_id: synapse[:relationship_id])
              return unless status[:synapse_id] == synapse[:id]

              parent = Legion::Data::Model::Task.where(id: task_key.split(':')[1].to_i, status: 'task.completed', cancelled_at: nil,
                                                       function_id: synapse[:source_function_id]).select(:tenant_id, :results).first
              return unless parent && parent.results.is_a?(String) && json_load(parent.results) == payload

              key = identity(payload: payload, tenant_id: parent.tenant_id)
              return unless key

              # Some pre-1.3.3 writers formatted this exact two-field scope
              # with whitespace. The stored claim already owns the revision.
              earlier = identity(payload: payload, tenant_id: parent.tenant_id, pretty: true)
              return if earlier != key && Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse[:id], evaluation_key: earlier).any?

              key
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :read_technical_parent)
              nil
            end

            def keyed?(key:, **)
              key.is_a?(String) && key.match?(/\A#{Regexp.escape(NAME)}:[a-f0-9]{64}:[a-f0-9]{64}\z/o)
            end

            def scope(tenant_id:, repository:, pretty: false, **)
              # Older legion-json passes pretty: false to adapters that still
              # indent it. Its public parser (since 1.2.1) accepts the same
              # fields without a formatting keyword. All new writers agree.
              fields = [tenant_id, repository]
              bytes = pretty ? json_dump(fields, pretty: true) : Legion::JSON.parser.dump(fields)
              "#{NAME}:#{Digest::SHA256.hexdigest(bytes)}:"
            end

            def measured_repository(row:, **)
              receipt = measurement(row: row)
              receipt[:repository] if receipt && receipt[:origin_status] == 'screened'
            end

            def measurement(row:, **)
              event, verdict, historical = receipt(row: row)
              return unless event && confirmed?(event: event, verdict: verdict, status: row[:target_status])

              { repository: event[:repository], origin_status: origin(row: row, event: event, verdict: verdict, historical: historical) }
            end

            # A neutral open issue can support a question. It never supplies
            # a passing or failing check. Raw descriptions stay in the source.
            def issue_observation(row:, **)
              event, verdict, historical = receipt(row: row)
              return unless event && matching_fields?(row: row, event: event, verdict: verdict)

              fields = event.slice(:kind, :number, :repository, :event_id, :revision, :head_sha, :occurred_at,
                                   :state, :state_reason, :created_at, :reopened_at, :issue_links, :closes)
              row.slice(:tenant_id, :task_id, :parent_id, :signal_id, :relationship_id, :synapse_id, :version)
                 .merge(fields, checks: verdict[:checks], verified: verdict[:verified], success: verdict[:success],
                                origin_status: origin(row: row, event: event, verdict: verdict, historical: historical))
            end

            private

            # Only the optional GitHub 0.3.12 reader can confirm a pair of
            # legacy records. It checks the current policy and local cache.
            # Never fetch a source or change stored task results during review.
            def origin(row:, event:, verdict:, historical:)
              return 'unverified' if historical

              legacy = [event, verdict].none? { |row| row.key?(:origin_status) || row.key?(:origin_policy) }
              screened = event[:origin_status] == 'screened' && verdict[:origin_status] == 'screened'
              return 'unverified' unless legacy || screened
              return screened ? 'screened' : 'unverified' unless defined?(Legion::Extensions::Github::Helpers::TechnicalOrigin)

              current = Legion::Extensions::Github::Helpers::TechnicalOrigin.read(
                event: event, tenant_id: row[:tenant_id], parent_id: row[:parent_id]
              )
              (current in { origin_status: 'screened' }) ? 'screened' : 'unverified'
            rescue IOError, SystemCallError, RuntimeError => e
              handle_exception(e, level: :warn, operation: :read_technical_origin)
              'unverified'
            end

            def matching_fields?(row:, event:, verdict:)
              keys = %i[repository number kind revision occurred_at issue_links created_at state_reason reopened_at]
              return false unless event.values_at(*keys) == verdict.values_at(*keys)
              return false unless event[:event_id] == verdict[:event_id] && verdict[:evidence_id] == event[:event_id]
              unless verdict[:status] == row[:target_status] && verdict[:case_id] == event[:source_id] && verdict[:candidate_id] == event[:revision]
                return false
              end

              return neutral_observation?(event: event, verdict: verdict) if row[:downstream_outcome] == 'skipped'
              return false unless event[:state] == 'MERGED' && event[:closes] == verdict[:closes]

              [verdict[:success] ? 'success' : 'failed', 'unverified'].include?(row[:downstream_outcome]) &&
                confirmed?(event: event, verdict: verdict, status: row[:target_status])
            end

            def neutral_observation?(event:, verdict:)
              return false unless verdict[:status] == 'task.skipped' && verdict[:verified] == false && verdict[:score].nil?
              return event[:state] == 'OPEN' && verdict[:reason] == 'open_issue' if event[:kind] == 'open_issue'

              event[:state] == 'MERGED' && event[:closes] == verdict[:closes] && !event[:issue_links].nil?
            end

            def receipt(row:)
              return unless receipt_route?(row: row)
              return unless row.values_at(:runner_class, :function) == [TARGET, 'evaluate_change']
              return unless row.values_at(:source_runner, :source_function) == [SOURCE, 'collect']
              return unless row.values_at(:canary_source, :canary_input, :canary_result, :canary_claim).all?(String)

              claim = json_load(row[:canary_claim])
              expected = "task:#{row[:parent_id]}:relationship:#{row[:relationship_id]}:child:0"
              return unless claim.is_a?(Hash) && claim[:task_key] == expected

              payload = json_load(row[:canary_source])
              key = identity(payload: payload, tenant_id: row[:tenant_id])
              return unless key && json_load(row[:canary_input]) == payload

              historical = key != row[:evaluation_key]
              return if historical && row[:evaluation_key] != identity(payload: payload, tenant_id: row[:tenant_id], pretty: true)

              verdict = json_load(row[:canary_result])
              return unless verdict.is_a?(Hash)
              return unless row.values_at(:task_id, :parent_id, :relationship_id) == verdict.values_at(:task_id, :parent_id, :relationship_id)

              [payload[:events].first, verdict, historical]
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :verify_technical_result, task_id: row[:task_id])
              nil
            end

            def canary_endpoints?(source:, target:)
              source.values_at(:extension, :namespace, :name, :remote_invocable) == ['github', SOURCE, 'collect', true] &&
                target.values_at(:extension, :namespace, :name, :remote_invocable) == ['eval_canary', TARGET, 'evaluate_change', true]
            end

            def bound_canary?(row:, include_disabled:)
              routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: row[:id]).limit(2).all
              return false unless routes.one?

              binding = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.observation_binding(synapse:          routes.first.values,
                                                                                                      include_disabled: include_disabled)
              binding && binding[:chain_id] == row[:chain_id] && row[:allow_new_chains] == false && row[:delay].zero? &&
                !row[:debug] && row.values_at(:conditions, :transformation, :engine).all?(&:nil?)
            end

            def receipt_route?(row:)
              return false unless row[:relationship_name] == NAME

              if row[:relationship_type] == 'chain'
                route = Legion::Extensions::Synapse::Data::Model::Synapse[row[:synapse_id]]
                return false unless route && route[:relationship_id] == row[:relationship_id]

                binding = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.observation_binding(synapse: route.values)
                return false unless binding && binding[:chain_id] == row[:chain_id]

              else
                return false unless row[:relationship_type] == TYPE
              end
              true
            end

            def identity(payload:, tenant_id:, pretty: false)
              return unless payload.is_a?(Hash) && payload[:success] == true && payload[:repository].is_a?(String)
              return unless payload[:events].is_a?(Array) && payload[:events].size == 1

              event = payload[:events].first
              return unless event.is_a?(Hash) && event[:repository] == payload[:repository] && event[:source] == 'github'
              return unless identified?(event: event)

              scope(tenant_id: tenant_id, repository: payload[:repository], pretty: pretty) + Digest::SHA256.hexdigest(event[:event_id])
            end

            def identified?(event:)
              return false unless event[:number].is_a?(Integer) && event[:number].positive? && event[:revision].is_a?(String) && !event[:revision].empty?

              kind = { 'open_issue' => 'issue', 'merged_pull_request' => 'pull' }[event[:kind]]
              return false unless kind && event[:source_id] == "github:#{event[:repository]}:#{kind}:#{event[:number]}"

              event[:event_id] == "#{event[:source_id]}:#{event[:revision]}"
            end

            def confirmed?(event:, verdict:, status:)
              return false unless verdict.is_a?(Hash) && verdict[:verified] == true
              return false unless verdict[:repository] == event[:repository] && verdict[:status] == status
              return false unless %w[task.completed task.failed].include?(status) && verdict[:success] == (status == 'task.completed')
              return false unless consistent_grade?(event: event, verdict: verdict)
              return false unless verdict[:case_id] == event[:source_id] && verdict[:candidate_id] == event[:revision]

              verdict[:evidence_id] == event[:event_id] && verdict[:event_id] == event[:event_id]
            end

            def consistent_grade?(event:, verdict:)
              return false unless event[:kind] == 'merged_pull_request' && event[:head_sha].is_a?(String) && event[:checks].is_a?(Hash)
              return false unless verdict[:head_sha] == event[:head_sha] && verdict[:checks] == event[:checks]

              counts = event[:checks].values_at(:passed, :failed, :pending, :skipped)
              return false unless counts.all? { |value| value.is_a?(Integer) && !value.negative? }

              passed, failed, pending = counts
              return false unless pending.zero? && (passed + failed).positive?
              return false if failed.zero? && counts.last.positive?

              verdict[:success] == failed.zero? && verdict[:score] == (verdict[:success] ? 1 : 0)
            end
          end
        end
      end
    end
  end
end
