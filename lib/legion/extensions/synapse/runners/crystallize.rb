# frozen_string_literal: true

require 'legion/data/model'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/data'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Crystallize
          include Legion::Settings::Helper

          def crystallize(signal_pairs: nil, threshold: settings[:crystallize][:emergence_threshold], **)
            signal_pairs ||= observed_task_pairs
            created = []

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

            { success: true, created: created, count: created.size }
          end

          private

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
