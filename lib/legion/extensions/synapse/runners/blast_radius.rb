# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/synapse/settings'
require 'legion/extensions/synapse/data'

module Legion
  module Extensions
    module Synapse
      module Runners
        module BlastRadius
          include Legion::Settings::Helper
          include Legion::Data::Helper
          include Legion::Logging::Helper

          TIER_CRITICAL = 'CRITICAL'
          TIER_HIGH     = 'HIGH'
          TIER_MED      = 'MED'
          TIER_LOW      = 'LOW'

          def compute(**)
            return { success: false, error: 'data unavailable' } unless data_connected?

            synapses = Legion::Data::Model::Synapse::Synapse.where(status: 'active').all
            return { success: true, updated: 0, skipped: 0 } if synapses.empty?

            graph = build_graph(synapses)
            updated = 0
            skipped = 0

            synapses.each do |synapse|
              depth, count = bfs_reachable(synapse.id, graph)
              tier = classify_tier(
                depth:      depth,
                downstream: count,
                throughput: synapse.baseline_throughput.to_f
              )

              synapse.update(
                propagation_depth:       depth,
                downstream_count:        count,
                blast_radius:            tier,
                blast_radius_updated_at: Time.now
              )
              updated += 1
            rescue Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :update_blast_radius, synapse_id: synapse.id)
              skipped += 1
            end

            { success: true, updated: updated, skipped: skipped }
          end

          def blast_tier(synapse_id:, **)
            synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
            return nil unless synapse

            synapse.blast_radius
          end

          def blast_multiplier_for(blast_radius_tier)
            tier = blast_radius_tier.to_s.upcase
            key = [TIER_LOW, TIER_MED, TIER_HIGH, TIER_CRITICAL].include?(tier) ? tier.downcase.to_sym : :unknown
            settings[:blast_radius][:multipliers][key]
          end

          def requires_llm_review?(blast_radius_tier)
            tier = blast_radius_tier.to_s.upcase
            [TIER_HIGH, TIER_CRITICAL].include?(tier)
          end

          private

          def build_graph(synapses)
            graph = Hash.new { |h, k| h[k] = [] }
            synapses.each do |s|
              next unless s.source_function_id && s.target_function_id

              graph[s.source_function_id] << s.target_function_id
            end
            graph
          end

          def bfs_reachable(synapse_id, graph)
            synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
            return [0, 0] unless synapse&.source_function_id && synapse.target_function_id

            start = synapse.source_function_id
            visited = {}
            queue = [[start, 0]]
            max_depth = 0
            reachable = 0

            until queue.empty?
              node, depth = queue.shift
              next if visited[node]

              visited[node] = true

              if depth.positive?
                reachable += 1
                max_depth = depth if depth > max_depth
              end

              graph[node].each do |neighbor|
                queue << [neighbor, depth + 1] unless visited[neighbor]
              end
            end

            [max_depth, reachable]
          end

          def classify_tier(depth:, downstream:, throughput:)
            limits = settings[:blast_radius][:thresholds]
            critical, high, med = limits.values_at(:critical, :high, :med)
            if depth > critical[:depth] || downstream > critical[:downstream] || throughput > critical[:throughput]
              TIER_CRITICAL
            elsif depth > high[:depth] || downstream > high[:downstream] || throughput > high[:throughput]
              TIER_HIGH
            elsif depth > med[:depth] || downstream > med[:downstream]
              TIER_MED
            else
              TIER_LOW
            end
          end
        end
      end
    end
  end
end
