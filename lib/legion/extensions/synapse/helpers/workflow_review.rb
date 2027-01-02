# frozen_string_literal: true

require 'legion/data/helper'
require 'legion/data/model'
require 'legion/json/helper'
require 'legion/logging/helper'
require 'legion/settings/helper'
require 'legion/extensions/synapse/helpers/workflow_forecast'
require 'legion/extensions/synapse/helpers/relationship_wrapper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        # Review a delivery from the registered Executive workflow. Business
        # payloads, names of people and model responses are never query inputs.
        class WorkflowReview
          include Legion::Data::Helper
          include Legion::JSON::Helper
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def initialize(**)
            @policy = settings[:workflow_review]
            @now = Time.now
          end

          # A held completion carries no grade. A correlated failure can still
          # settle that review, without reopening any scored delivery.
          def self.signals_awaiting_failure(**)
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.unscored.or(
              downstream_outcome:  'unverified',
              target_runner_class: Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET,
              target_function:     Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_FUNCTION
            )
          end

          def review_completion_outcome(signal:, **)
            return unless available? && review_route_id == signal[:synapse_id]

            tasks = Sequel[:tasks]
            row = review_deliveries.where(Sequel[:synapse_signals][:id] => signal[:id], tasks[:id] => signal[:task_id], tasks[:status] => 'task.completed')
                                   .select_append(tasks[:results]).first
            # A notification may arrive before the destination commits.
            return unless row
            return :unverified unless row[:results].is_a?(String) && row[:parent_id] > @after_task_id

            review_summary(row: row, since: row[:created_at], exact: true) ? :success : :unverified
          end

          def ready?(synapse:, payload:, review_task:, evaluation_key:, **)
            return false unless payload == { status: 'ready' } && review_task.is_a?(Hash) && review_task.key?(:tenant_id)
            return false unless valid_tenant?(tenant_id: review_task[:tenant_id])
            return false unless available? && synapse[:id] == review_route_id

            parent_id = review_task[:parent_id]
            return false unless parent_id.is_a?(Integer) && parent_id > @after_task_id
            return false unless evaluation_key == "task:#{parent_id}:relationship:#{synapse[:relationship_id]}:child:0"

            if !synapse[:observation_binding].nil? && !bound_review_ready?(synapse: synapse, review_task: review_task, evaluation_key: evaluation_key)
              return false
            end

            source = Legion::Data::Model::Task.where(id: parent_id, function_id: synapse[:source_function_id], tenant_id: review_task[:tenant_id],
                                                     status: 'task.completed', cancelled_at: nil)
            ready_receipt?(value: source.get(:results))
          end

          def review(status:, task_id:, parent_id:, master_id:, **context)
            skipped = { success: false, status: 'task.skipped', reason: :unverified_review }
            return skipped unless status == 'ready' && task_id.is_a?(Integer) && parent_id.is_a?(Integer)
            return skipped unless available? && review_route_id && parent_id > @after_task_id

            return skipped unless observe_review!(task_id: task_id, status: status, context: context)

            @now = Time.now
            row = review_deliveries.where(Sequel[:tasks][:id] => task_id, Sequel[:tasks][:status] => %w[task.queued task.running],
                                          Sequel[:synapse_signals][:downstream_outcome] => nil).first
            return skipped unless row && valid_key?(row: row) && ready_receipt?(value: row[:source_receipt])
            return skipped unless parent_id == row[:parent_id] && master_id == row[:master_id]
            return skipped if context.key?(:tenant_id) && context[:tenant_id] != row[:tenant_id]

            result = summarize(tenant_id: row[:tenant_id], review_task_id: task_id, review_signal_id: row[:signal_id])
            log.info("review_workflow task_id=#{task_id} measured=#{result[:measured]} checks=#{result[:checks].size} " \
                     "recoveries=#{result[:recoveries].size}")
            result
          end

          def history(tenant_id:, limit:, since:, include_reviews: false, **)
            raise ArgumentError, 'workflow review tenant_id must be a string or nil' unless valid_tenant?(tenant_id: tenant_id)

            include_reviews = include_reviews == true
            result = { success: true, checks: [], recoveries: [] }
            result[:reviews] = [] if include_reviews
            return result.merge(success: false, reason: :unavailable) unless available?
            return result unless review_route_id

            limit ||= @policy[:max_checks]
            since ||= @now - @policy[:window_seconds]
            raise ArgumentError, 'workflow review limit must be positive' unless limit.is_a?(Integer) && limit.positive?
            raise ArgumentError, 'workflow review cutoff must be a Time' unless since.is_a?(Time)

            count = include_reviews ? [limit, @policy[:max_checks]].min : 1
            rows = completed_reviews.where(Sequel[:tasks][:tenant_id] => tenant_id).limit(count).all
            return result if rows.empty?

            result[:reviews] = rows.filter_map { |row| review_summary(row: row, since: since) } if include_reviews
            result.merge(recent_findings(row: rows.first, limit: limit, since: since, include_reviews: include_reviews))
          end

          def available?(**)
            return false if settings[:enabled] == false
            return false unless @policy[:enabled] == true
            return false unless (%w[task relationship function runner extension] - Array(Legion::Data::Models.loaded_models)).empty?
            return false unless data_connected?

            %i[history_limit window_seconds min_failures max_checks citation_limit].each do |key|
              value = @policy[key]
              raise ArgumentError, "workflow_review.#{key} must be a positive integer" unless value.is_a?(Integer) && value.positive?
            end
            raise ArgumentError, 'workflow_review.min_failures exceeds history_limit' if @policy[:min_failures] > @policy[:history_limit]

            true
          end

          def review_route_id(**)
            return @review_route_id if defined?(@review_route_id)

            wrapper = Legion::Extensions::Synapse::Helpers::RelationshipWrapper
            ids = Legion::Data::Model::Relationship.where(
              name: Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_NAME,
              relationship_type: [Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TYPE, 'chain'], active: true
            ).limit(2).select_map(:id)
            return unless ids.one?

            status = wrapper.status(relationship_id: ids.first)
            return unless status[:success]

            @after_task_id = status.fetch(:after_task_id, 0)
            @review_route_id = status[:synapse_id]
          end

          def completed_reviews(**)
            tasks = Sequel[:tasks]
            signals = Sequel[:synapse_signals]
            review_deliveries.where(tasks[:status] => 'task.completed', signals[:downstream_outcome] => 'success')
                             .exclude(tasks[:results] => nil).select_append(tasks[:results]).reverse_order(signals[:id])
          end

          def verified_report(row:, through_signal_id: nil, **)
            empty = { checks: [], recoveries: [] }
            reported = saved_report(row: row)
            return empty unless reported && reported[:measured] == true

            actual = summarize(tenant_id: row[:tenant_id], review_task_id: row[:task_id], through_signal_id: through_signal_id)
            empty.each_key do |kind|
              next unless reported[kind].is_a?(Array)

              # Origin is a current eligibility decision. Legacy reports lack
              # it, and a local recheck can expire without changing the facts.
              saved = reported[kind].first(@policy[:max_checks]).grep(Hash).to_set { |record| record.except(:origin_status) }
              empty[kind] = actual[kind].select { |record| saved.include?(record.except(:origin_status)) }
            end
            empty
          end

          def observations(tenant_id:, repository: nil, **)
            tasks = Sequel[:tasks]
            signals = Sequel[:synapse_signals]
            success = { tasks[:status] => 'task.completed', signals[:downstream_outcome] => 'success' }
            failure = { tasks[:status] => %w[task.failed task.exception], signals[:downstream_outcome] => 'failed' }
            held = { tasks[:status] => %w[task.completed task.failed], signals[:downstream_outcome] => 'unverified',
                     Sequel[:relationships][:relationship_type] => Legion::Extensions::Synapse::Helpers::TechnicalCanary::TYPE }
            changed = Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: signals[:synapse_id])
                                                                               .where(Sequel[:synapse_mutations][:created_at] >= signals[:created_at])
            rows = repository_scope(rows: deliveries, repository: repository, tenant_id: tenant_id)
            rows.where(tasks[:tenant_id] => tenant_id).where(Sequel.|(success, failure, held))
                .exclude(changed.exists)
                .exclude(Sequel[:relationships][:relationship_type] => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TYPE)
                .exclude(signals[:target_runner_class] => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET,
                         signals[:target_function]     => Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_FUNCTION)
          end

          def valid_key?(row:, **)
            key = row[:evaluation_key]
            route = Legion::Extensions::Synapse::Data::Model::Synapse[row[:synapse_id]]
            if route && !route.values[:observation_binding].nil?
              require 'legion/extensions/synapse/integration'
              evidence = Legion::Extensions::Synapse::Integration.observation(task_id: row[:task_id])
              return false unless evidence && evidence[:synapse_id] == row[:synapse_id] && evidence[:evaluation_key] == key
            end
            if row[:relationship_type] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::TYPE ||
               row[:relationship_name] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::NAME
              return !Legion::Extensions::Synapse::Helpers::TechnicalCanary.measured_repository(row: row).nil?
            end

            prefix = "task:#{row[:parent_id]}:relationship:#{row[:relationship_id]}:child:"
            return key == "#{prefix}0" if row[:synapse_id] == review_route_id

            key.is_a?(String) && key.start_with?(prefix) && key.delete_prefix(prefix).match?(/\A\d+\z/)
          end

          def measured_outcome(signal:, **)
            row = deliveries.where(Sequel[:synapse_signals][:id] => signal[:id], Sequel[:tasks][:id] => signal[:task_id]).first
            return unless row && %w[task.completed task.failed task.exception].include?(row[:target_status])
            return :unverified unless Legion::Extensions::Synapse::Helpers::TechnicalCanary.measured_repository(row: row)

            row[:target_status] == 'task.completed' ? :success : :failed
          end

          def issue_deliveries(**)
            return unless @policy[:issue_references] == true && available? && review_route_id

            ids = Legion::Data::Model::Relationship.where(
              name: Legion::Extensions::Synapse::Helpers::TechnicalCanary::NAME,
              relationship_type: Legion::Extensions::Synapse::Helpers::TechnicalCanary::TYPE, active: true
            ).limit(2).select_map(:id)
            return unless ids.one?

            route = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.status(relationship_id: ids.first)
            return unless route[:success] && route[:enrolled]

            deliveries.where(Sequel[:synapse_signals][:synapse_id]         => route[:synapse_id],
                             Sequel[:synapse_signals][:downstream_outcome] => %w[success failed skipped unverified])
          end

          # A later report can still prove recovery after the issuing report
          # was withdrawn. Validate the prediction at its own observation boundary.
          def issuing_review?(inputs:, **)
            return false unless inputs.is_a?(Hash) && inputs.key?(:tenant_id) && valid_tenant?(tenant_id: inputs[:tenant_id])
            return false unless inputs.values_at(:review_task_id, :through_signal_id).all? { |id| id.is_a?(Integer) && id.positive? }

            return false if inputs.key?(:after_task_id) && !(inputs[:after_task_id].is_a?(Integer) && inputs[:after_task_id] >= inputs[:review_task_id])

            tasks = Sequel[:tasks]
            reports = completed_reviews.where(tasks[:id] => inputs[:review_task_id], tasks[:tenant_id] => inputs[:tenant_id]).limit(2).all
            return false unless reports.one? && reports.first[:signal_id] <= inputs[:through_signal_id]

            original = verified_report(row: reports.first, through_signal_id: inputs[:through_signal_id])
            original[:checks].any? do |finding|
              next false if finding[:repository] && finding[:origin_status] != 'screened'

              finding.except(:origin_status) == inputs.except(:tenant_id, :through_signal_id, :after_task_id, :origin_status)
            end
          end

          def workflow_proposals(synapse_id:, tenant_id:, repository: nil, **)
            proposals = Sequel[:synapse_proposals]
            signals = Sequel[:synapse_signals]
            candidates = Legion::Extensions::Synapse::Data::Model::SynapseProposal.join(:synapse_signals, id: proposals[:signal_id])
                                                                                  .join(:tasks, id: signals[:task_id])
                                                                                  .where(proposals[:synapse_id]     => synapse_id,
                                                                                         signals[:synapse_id]       => synapse_id,
                                                                                         proposals[:proposal_type]  => 'workflow_review',
                                                                                         Sequel[:tasks][:tenant_id] => tenant_id)
                                                                                  .select_all(:synapse_proposals)
            repository_scope(rows: candidates, repository: repository, tenant_id: tenant_id)
          end

          # Sliding a bounded history window past the start of a streak must
          # not produce a second prediction without an intervening recovery.
          def prior_review(entry:, tenant_id:, verify: false, **)
            previous = workflow_proposals(synapse_id: entry[:synapse_id], repository: entry[:repository], tenant_id: tenant_id)
                       .reverse_order(Sequel[:synapse_proposals][:id]).first
            return unless previous

            previous = previous.values
            # The stored episode already owns its question even if the
            # question's inputs can no longer substantiate a public grade.
            return previous if !verify && previous[:signal_id] == entry[:episode_signal_id]

            inputs = json_load(previous[:inputs]) if previous[:inputs].is_a?(String)
            return unless inputs.is_a?(Hash) && inputs[:version] == entry[:version]

            if verify
              fields = %i[synapse_id relationship_id runner_class function repository]
              return unless inputs[:tenant_id] == tenant_id && inputs[:episode_signal_id] == previous[:signal_id]
              return unless inputs.slice(*fields) == entry.slice(*fields) && issuing_review?(inputs: inputs)
            end

            signals = Sequel[:synapse_signals]
            successes = observations(tenant_id: tenant_id, repository: entry[:repository])
                        .where(signals[:synapse_id] => entry[:synapse_id], Sequel[:tasks][:status] => 'task.completed')
                        .where(signals[:id] > previous[:signal_id]).where(signals[:id] < entry[:episode_signal_id])
            previous unless successes.limit(@policy[:history_limit]).all.any? { |row| valid_key?(row: row) }
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_workflow_prediction, proposal_id: previous[:id])
            nil
          end

          private

          def bound_review_ready?(synapse:, review_task:, evaluation_key:)
            require 'legion/extensions/synapse/integration'
            evidence = Legion::Extensions::Synapse::Integration.observation(task_id: review_task[:task_id])
            return false unless evidence && evidence[:synapse_id] == synapse[:id] && evidence[:evaluation_key] == evaluation_key

            child = Legion::Data::Model::Task[evidence[:task_id]]
            parent = Legion::Data::Model::Task[evidence[:parent_id]]
            return false unless child && parent && child[:function_args].is_a?(String) && parent[:results].is_a?(String)

            json_load(child[:function_args]) == json_load(parent[:results])
          end

          def observe_review!(task_id:, status:, context:)
            route = Legion::Extensions::Synapse::Data::Model::Synapse[review_route_id]
            unless route.values[:observation_binding].nil?
              require 'legion/extensions/synapse/integration'
              evidence = Legion::Extensions::Synapse::Integration.observation(task_id: task_id, **context.slice(:attempt_id, :execution_token))
              return false unless evidence && ready?(synapse: route.values, payload: { status: status },
                                                     review_task: evidence, evaluation_key: evidence[:evaluation_key])

              Legion::Extensions::Synapse::Integration.record_observation!(
                task_id: task_id, runner_class: Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_TARGET,
                function: Legion::Extensions::Synapse::Helpers::RelationshipWrapper::REVIEW_FUNCTION,
                **context.slice(:attempt_id, :execution_token)
              )
            end

            true
          end

          def repository_scope(rows:, repository:, tenant_id:)
            return rows unless repository

            prefix = Legion::Extensions::Synapse::Helpers::TechnicalCanary.scope(tenant_id: tenant_id, repository: repository)
            rows.where(Sequel.like(Sequel[:synapse_signals][:evaluation_key], "#{prefix}%"))
          end

          def recent_findings(row:, limit:, since:, include_reviews:)
            verified_report(row: row).transform_values do |entries|
              recent = entries.select { |entry| entry[:latest_at] >= since.to_i }
              recent.first(limit).map { |entry| with_review_ids(entry: entry, tenant_id: row[:tenant_id], include_reviews: include_reviews) }
            end
          end

          def saved_report(row:)
            return unless valid_key?(row: row) && ready_receipt?(value: row[:source_receipt])

            result = json_load(row.fetch(:results))
            result if result.is_a?(Hash) && result[:success] == true
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :read_workflow_review, task_id: row[:task_id])
            nil
          end

          # Later deliveries invalidate a current recommendation but must not
          # turn a verified earlier idle run into an apparent missing job.
          def review_summary(row:, since:, exact: false, **)
            return if row[:created_at] < since

            reported = saved_report(row: row)
            return unless reported

            through = reported.fetch(:through_signal_id, row[:signal_id])
            return unless through.is_a?(Integer) && through >= row[:signal_id]

            actual = summarize(tenant_id: row[:tenant_id], review_task_id: row[:task_id], through_signal_id: through,
                               review_signal_id: exact ? row[:signal_id] : nil)
            return if exact && reported != actual
            return unless reported.slice(*actual.keys) == actual

            { task_id: row[:task_id], measured: actual[:measured], check_count: actual[:checks].size, recovery_count: actual[:recoveries].size }
          end

          def valid_tenant?(tenant_id:)
            tenant_id.nil? || (tenant_id.is_a?(String) && !tenant_id.empty?)
          end

          def review_deliveries
            deliveries.where(Sequel[:synapse_signals][:synapse_id] => review_route_id)
                      .select_append(Sequel[:parents][:results].as(:source_receipt))
          end

          def ready_receipt?(value:)
            return false unless value.is_a?(String)

            receipt = json_load(value)
            [{ success: true, status: 'ready' }, { success: true, status: 'ready', initiative: { status: 'ready', stage: 'verify' } }].include?(receipt)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: :validate_workflow_source)
            false
          end

          def task_pairs
            active = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.active_functions
            signals = Sequel[:synapse_signals]
            tasks = Sequel[:tasks]
            parents = Sequel[:parents]
            parent_scope = Sequel.|({ tasks[:tenant_id] => parents[:tenant_id] }, { tasks[:tenant_id] => nil, parents[:tenant_id] => nil })
            Legion::Extensions::Synapse::Data::Model::SynapseSignal
              .join(:tasks, id: signals[:task_id])
              .join(Sequel.as(:tasks, :parents), id: tasks[:parent_id])
              .join(:synapses, id: signals[:synapse_id])
              .join(:relationships, id: Sequel[:synapses][:relationship_id])
              .join(active.as(:source), id: parents[:function_id])
              .join(active.as(:target), id: tasks[:function_id])
              .where(parent_scope)
              .where(parents[:status] => 'task.completed', parents[:cancelled_at] => nil, tasks[:cancelled_at] => nil,
                     Sequel[:target][:remote_invocable] => true)
          end

          def deliveries
            signals = Sequel[:synapse_signals]
            routes = Sequel[:synapses]
            edges = Sequel[:relationships]
            tasks = Sequel[:tasks]
            target = Sequel[:target]
            model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
            observed = model.instant(value: signals[:created_at])
            task_pairs
              .where(signals[:created_at] >= model.instant(value: @now - @policy[:window_seconds]))
              .where(signals[:created_at] <= model.instant(value: @now))
              .where(signals[:passed_attention] => true, signals[:transform_success] => true,
                     signals[:target_runner_class] => target[:namespace], signals[:target_function] => target[:name],
                     Sequel[:source][:id] => routes[:source_function_id], target[:id] => routes[:target_function_id],
                     tasks[:relationship_id] => edges[:id], routes[:status] => 'active', routes[:origin] => 'explicit',
                     edges[:active] => true, edges[:trigger_id] => routes[:source_function_id], edges[:action_id] => routes[:target_function_id])
              .select(signals[:id].as(:signal_id), signals[:synapse_id], signals[:task_id], signals[:downstream_outcome],
                      observed.as(:created_at), signals[:evaluation_key], tasks[:parent_id], tasks[:master_id], tasks[:relationship_id],
                      tasks[:tenant_id], target[:namespace].as(:runner_class), target[:name].as(:function), routes[:version])
              .select_append(*measurement_fields)
              .naked
          end

          def measurement_fields
            edges = Sequel[:relationships]
            # Keep ordinary business results out of the technical review.
            canary = Legion::Extensions::Synapse::Helpers::TechnicalCanary
            condition = { edges[:relationship_type] => [canary::TYPE, 'chain'], edges[:name] => canary::NAME,
                          Sequel[:source][:namespace] => canary::SOURCE, Sequel[:source][:name] => 'collect',
                          Sequel[:target][:namespace] => canary::TARGET, Sequel[:target][:name] => 'evaluate_change' }
            [edges[:relationship_type], edges[:name].as(:relationship_name), edges[:chain_id], Sequel[:tasks][:status].as(:target_status),
             Sequel[:source][:namespace].as(:source_runner), Sequel[:source][:name].as(:source_function),
             Sequel.case({ condition => Sequel[:parents][:results] }, nil).as(:canary_source),
             Sequel.case({ condition => Sequel[:tasks][:function_args] }, nil).as(:canary_input),
             Sequel.case({ condition => Sequel[:tasks][:results] }, nil).as(:canary_result),
             Sequel.case({ condition => Sequel[:synapse_signals][:evaluation_result] }, nil).as(:canary_claim)]
          end

          def summarize(tenant_id:, review_task_id:, through_signal_id: nil, review_signal_id: nil)
            candidates = observations(tenant_id: tenant_id)
            candidates = candidates.where(Sequel[:synapse_signals][:id] <= through_signal_id) if through_signal_id
            rows = candidates.reverse_order(Sequel[:synapse_signals][:id]).limit(@policy[:history_limit]).all
            rows = rows.filter_map { |row| observation(row: row) }.uniq { |row| row[:task_id] }
            episodes = rows.group_by { |row| row.values_at(:synapse_id, :repository) }.values.filter_map do |history|
              episode(history: history.reverse, review_task_id: review_task_id)
            end
            recoveries, checks = episodes.partition { |entry| entry.key?(:recovery_id) }
            result = { success: true, measured: rows.any?, checks: checks.first(@policy[:max_checks]), recoveries: recoveries.first(@policy[:max_checks]) }
            # A queued review can see deliveries accepted after its own signal.
            result[:through_signal_id] = rows.first[:signal_id] if review_signal_id && rows.any? && rows.first[:signal_id] > review_signal_id
            result
          end

          def observation(row:)
            if row[:relationship_type] == Legion::Extensions::Synapse::Helpers::TechnicalCanary::TYPE
              receipt = Legion::Extensions::Synapse::Helpers::TechnicalCanary.measurement(row: row)
              return unless receipt

              row.merge(receipt, downstream_outcome: row[:target_status] == 'task.completed' ? 'success' : 'failed')
            elsif valid_key?(row: row)
              row
            end
          end

          def episode(history:, review_task_id:)
            last = history.rindex { |row| row[:downstream_outcome] == 'failed' }
            return unless last

            streak = history.take(last + 1)
            previous = streak.rindex { |row| row[:downstream_outcome] == 'success' }
            failures = previous ? streak.drop(previous + 1) : streak
            return if failures.size < @policy[:min_failures]

            recovery = history[last + 1]
            entry = failures.last.slice(:synapse_id, :relationship_id, :runner_class, :function, :version, :repository)
            if entry[:repository]
              screened = [*failures, recovery].compact.all? { |row| row[:origin_status] == 'screened' }
              entry[:origin_status] = screened ? 'screened' : 'unverified'
            end
            entry.merge!(review_task_id: review_task_id, failures: failures.size, episode_signal_id: failures.first[:signal_id],
                         task_ids: failures.last(@policy[:citation_limit]).map { |row| row[:task_id] },
                         latest_at: (recovery || failures.last)[:created_at].to_i)
            entry[:recovery_id] = recovery[:task_id] if recovery
            entry
          end

          def with_review_ids(entry:, tenant_id:, include_reviews:)
            proposal = prior_review(entry: entry, tenant_id: tenant_id, verify: true)
            return entry unless proposal

            forecast = Legion::Extensions::Synapse::Helpers::WorkflowForecast.new(review: self, proposal: proposal)
            entry.merge(forecast.projection(include_reviews: include_reviews))
          end
        end
      end
    end
  end
end
