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
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            recover_task_outcomes if signal_pairs.nil?
            created = signal_pairs.nil? ? enroll_relationships : []
            signal_pairs ||= observed_task_pairs
            log.debug { "crystallize threshold=#{threshold}" }

            signal_pairs.each do |pair|
              next if pair[:count] < threshold
              next if synapse_exists?(pair[:source_function_id], pair[:target_function_id])

              synapse = Legion::Data::Model::Synapse::Synapse.create(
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

            pending = ids.uniq - Legion::Data::Model::Synapse::Synapse.where(relationship_id: ids).select_map(:relationship_id)
            return [] if pending.empty?

            # A selected relationship can be visible to several hosts. Recheck
            # inside the transaction and leave already learned state alone.
            model = Legion::Data::Model::Relationship
            options = model.db.database_type == :sqlite ? { mode: :immediate } : {}
            targets = Legion::Data::Model::Function.where(active: true, remote_invocable: true).select(:id)
            model.db.transaction(**options) do
              rows = model.where(id: pending, active: true, action_id: targets).exclude(trigger_id: nil).order(:id).for_update.all
              missing = pending - rows.map(&:id)
              log.warn("crystallize skipped unavailable relationships=#{missing.join(',')}") unless missing.empty?
              existing = Legion::Data::Model::Synapse::Synapse.where(relationship_id: pending).select_map(:relationship_id)
              rows.filter_map do |relationship|
                next if existing.include?(relationship.id)

                synapse = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.wrap(relationship: relationship)
                log.info("crystallize enrolled relationship_id=#{relationship.id} synapse_id=#{synapse.id}")
                { id: synapse.id, source: synapse.source_function_id, target: synapse.target_function_id }
              end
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
            children.each do |child|
              source = parents[child[:parent_id]]
              counts[[source, child[:function_id]]] += 1 if source
            end
            counts.map do |(source, target), count|
              { source_function_id: source, target_function_id: target, count: count }
            end
          end

          def synapse_exists?(source_id, target_id)
            Legion::Data::Model::Synapse::Synapse.where(
              source_function_id: source_id,
              target_function_id: target_id
            ).any?
          end
        end
      end
    end
  end
end
