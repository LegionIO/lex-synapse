# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/data/model'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/relationship_wrapper'
require 'legion/extensions/synapse/data'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Crystallize
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def crystallize(signal_pairs: nil, threshold: settings[:crystallize][:emergence_threshold], **)
            return { success: true, created: [], count: 0 } unless settings[:crystallize][:enabled] == true

            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            recover_task_outcomes if signal_pairs.nil?
            created = signal_pairs.nil? ? enroll_relationships : []
            signal_pairs ||= observed_task_pairs
            log.debug { "crystallize threshold=#{threshold}" }

            signal_pairs.each do |pair|
              next if pair[:count] < threshold
              next if crystallized_synapse_exists?(pair[:source_function_id], pair[:target_function_id], relationship_id: pair[:relationship_id],
                                     chain_id: pair[:chain_id], tenant_id: pair[:tenant_id])
              next if pair[:relationship_id]

              synapse = Legion::Extensions::Synapse::Data::Model::Synapse.create(
                source_function_id: pair[:source_function_id],
                target_function_id: pair[:target_function_id],
                routing_strategy:   settings[:routing_strategy],
                origin:             'emergent',
                confidence:         Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: :emergent),
                status:             'observing'
              )
              created << { id: synapse.id, source: pair[:source_function_id], target: pair[:target_function_id] }
            end

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if created.empty?
              log.debug { "crystallize no new relationships duration_ms=#{elapsed}" }
            else
              log.info("crystallize created=#{created.size} threshold=#{threshold} duration_ms=#{elapsed}")
            end
            { success: true, created: created, count: created.size }
          end

          private

          def recover_task_outcomes
            limit = settings[:crystallize][:outcome_recovery_limit]
            raise ArgumentError, 'extensions.synapse.crystallize.outcome_recovery_limit must be a nonnegative integer' unless limit.is_a?(Integer) && limit >= 0
            return if limit.zero?

            # Standalone clients may not have the host's task and function tables.
            return unless (%w[task function runner] - Array(Legion::Data::Models.loaded_models)).empty?

            require 'legion/extensions/synapse/integration'
            Legion::Extensions::Synapse::Integration.recover_outcomes(limit: limit)
          end

          def enroll_relationships
            ids = settings[:crystallize][:relationship_ids]
            unless ids.is_a?(Array) && ids.all? { |id| id.is_a?(Integer) && id.positive? }
              raise ArgumentError, 'extensions.synapse.crystallize.relationship_ids must contain positive integers'
            end
            return [] if ids.empty?

            pending = ids.uniq - Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: ids).select_map(:relationship_id)
            return [] if pending.empty?

            pending.filter_map do |id|
              result = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.enroll(relationship_id: id)
              unless result[:success]
                log.warn("crystallize skipped relationship_id=#{id} reason=#{result[:reason]}")
                next
              end
              next unless result[:created]

              log.info("crystallize enrolled relationship_id=#{id} synapse_id=#{result[:synapse_id]}")
              { id: result[:synapse_id], source: result[:source_function_id], target: result[:target_function_id] }
            end
          end

          def observed_task_pairs
            # Standalone clients may supply explicit pairs without loading the host task history.
            return [] unless Array(Legion::Data::Models.loaded_models).include?('task')

            limit = settings[:crystallize][:traffic_sample_limit]
            return [] unless limit.positive?

            children = Legion::Data::Model::Task.where(status: 'task.completed').exclude(parent_id: nil)
                                                .exclude(function_id: nil).reverse_order(:id).limit(limit).all
            parents = Legion::Data::Model::Task.where(id: children.map { |child| child[:parent_id] })
                                               .select_map(%i[id function_id]).to_h
            counts = Hash.new(0)
            bound = []
            children.each do |child|
              present, evidence = bound_task_observation(child: child)
              if present
                bound << evidence if evidence
                next
              end
              source = parents[child[:parent_id]]
              counts[[source, child[:function_id]]] += 1 if source
            end
            pairs = counts.map do |(source, target), count|
              { source_function_id: source, target_function_id: target, count: count }
            end
            unique = bound.group_by { |row| row.values_at(:synapse_id, :evaluation_key) }.values.select(&:one?).map(&:first)
            fields = %i[source_function_id target_function_id relationship_id chain_id tenant_id]
            unique.group_by { |row| row.values_at(:source_function_id, :target_function_id, :relationship_id, :chain_id, :tenant_id) }.each do |identity, rows|
              pairs << fields.zip(identity).to_h.merge(count: rows.size)
            end
            pairs
          end

          def bound_task_observation(child:)
            return [false, nil] unless child.values[:relationship_id]

            routes = Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: child[:relationship_id]).limit(2).all
            return [false, nil] unless routes.any? { |route| !route.values[:observation_binding].nil? }

            require 'legion/extensions/synapse/integration'
            [true, Legion::Extensions::Synapse::Integration.observation(task_id: child.id)]
          end

          def crystallized_synapse_exists?(source_id, target_id, relationship_id: nil, chain_id: nil, tenant_id: nil, **)
            rows = Legion::Extensions::Synapse::Data::Model::Synapse.where(source_function_id: source_id, target_function_id: target_id)
            return rows.any? if relationship_id.nil?

            routes = rows.where(relationship_id: relationship_id).limit(2).all
            return false unless routes.one? && tenant_id == Legion::Settings.dig(:data, :tenant_id)

            binding = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.observation_binding(synapse: routes.first.values)
            binding && binding[:chain_id] == chain_id
          end
        end
      end
    end
  end
end
