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

          # Standalone clients do not load the optional Host definition DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :compute,
                       desc:        'Recompute blast-radius tiers from the active synapse graph.',
                       mcp_exposed: false,
                       inputs:      {},
                       outputs:     { success: { type: :boolean }, updated: { type: :integer }, skipped: { type: :integer },
                                  error: { type: :string, required: false } }
            definition :blast_tier,
                       desc: 'Read the stored blast-radius tier for one synapse.',
                       mcp_exposed: false, idempotent: true,
                       inputs: { synapse_id: { type: :integer, required: true } },
                       outputs: { success: { type: :boolean }, synapse_id: { type: :integer }, tier: { type: :string, required: false },
                                  error: { type: :string, required: false } }
          end

          def compute(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            unless data_connected?
              log.warn('compute blast radius skipped reason=data_unavailable')
              return { success: false, error: 'data unavailable' }
            end

            synapses = Legion::Extensions::Synapse::Data::Model::Synapse.where(status: 'active').all
            log.debug { "compute blast radius active=#{synapses.size}" }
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

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("compute blast radius updated=#{updated} skipped=#{skipped} duration_ms=#{elapsed}")
            { success: true, updated: updated, skipped: skipped }
          end

          def blast_tier(synapse_id:, **)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            log.debug { "blast_tier synapse_id=#{synapse_id} tier=#{synapse&.blast_radius}" }
            return { success: false, synapse_id: synapse_id, error: 'synapse not found' } unless synapse

            { success: true, synapse_id: synapse.id, tier: synapse.blast_radius }
          end

          private

          def blast_multiplier_for(blast_radius_tier)
            tier = blast_radius_tier.to_s.upcase
            key = [TIER_LOW, TIER_MED, TIER_HIGH, TIER_CRITICAL].include?(tier) ? tier.downcase.to_sym : :unknown
            log.debug { "blast_multiplier_for tier=#{tier} selected=#{key}" }
            settings[:blast_radius][:multipliers][key]
          end

          def requires_llm_review?(blast_radius_tier)
            tier = blast_radius_tier.to_s.upcase
            required = [TIER_HIGH, TIER_CRITICAL].include?(tier)
            log.debug { "requires_llm_review tier=#{tier} required=#{required}" }
            required
          end

          def build_graph(synapses)
            graph = Hash.new { |h, k| h[k] = [] }
            synapses.each do |s|
              next unless s.source_function_id && s.target_function_id

              graph[s.source_function_id] << s.target_function_id
            end
            graph
          end

          def bfs_reachable(synapse_id, graph)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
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
