# frozen_string_literal: true

require 'legion/extensions/synapse/data/models/synapse'
require 'legion/extensions/synapse/data/models/synapse_mutation'
require 'legion/extensions/synapse/data/models/synapse_signal'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/reporting_tools'

module Legion
  module Extensions
    module Synapse
      module Runners
        module GaiaReport
          extend Legion::Extensions::Synapse::Helpers::ReportingTools

          # These aggregate reports work without the optional host tool DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :gaia_summary,
                       desc: 'Summarize routing health, confidence and blast radius across synapses.',
                       remote_invocable: true, mcp_exposed: true, idempotent: true,
                       inputs: {},
                       outputs: { success: { type: :boolean }, total_synapses: { type: :integer }, health_score: { type: :number } }
            definition :gaia_reflection,
                       desc: 'Summarize routing health and group recent mutation counts by type and trigger.',
                       remote_invocable: true, mcp_exposed: true, idempotent: true,
                       inputs: {},
                       outputs: { success: { type: :boolean }, summary: { type: :object }, mutations_1h: { type: :integer } }
          end

          def gaia_summary(**)
            Legion::Extensions::Synapse::Data::Model.define_synapse_model
            synapses = Legion::Extensions::Synapse::Data::Model::Synapse.all
            active = synapses.select { |s| s.status == 'active' }
            dampened = synapses.select { |s| s.status == 'dampened' }
            observing = synapses.select { |s| s.status == 'observing' }

            pain_threshold = Legion::Extensions::Synapse::Settings.section(name: :confidence)[:elevated_pain_threshold]
            elevated_pain = active.select { |s| s.confidence < pain_threshold }

            {
              success:             true,
              total_synapses:      synapses.size,
              active_count:        active.size,
              dampened_count:      dampened.size,
              observing_count:     observing.size,
              elevated_pain_count: elevated_pain.size,
              avg_confidence:      avg_confidence(active),
              emergent_candidates: observing.size,
              health_score:        compute_health_score(active, dampened, elevated_pain),
              blast_distribution:  blast_distribution(synapses)
            }
          end

          def gaia_reflection(**)
            Legion::Extensions::Synapse::Data::Model.define_synapse_mutation_model
            summary = gaia_summary
            recent_mutations = Legion::Extensions::Synapse::Data::Model::SynapseMutation
                               .where { created_at >= Time.now - 3600 }
                               .all

            {
              success:           true,
              summary:           summary,
              mutations_1h:      recent_mutations.size,
              mutation_types:    recent_mutations.map(&:mutation_type).tally,
              mutation_triggers: recent_mutations.map(&:trigger).tally
            }
          end

          private

          def avg_confidence(synapses)
            return 0.0 if synapses.empty?

            (synapses.sum(&:confidence) / synapses.size).round(4)
          end

          def compute_health_score(active, dampened, elevated_pain)
            return 1.0 if active.empty? && dampened.empty?

            total = active.size + dampened.size
            healthy = active.size - elevated_pain.size
            (healthy.to_f / total).round(4).clamp(0.0, 1.0)
          end

          def blast_distribution(synapses)
            tiers = %w[LOW MED HIGH CRITICAL]
            dist = tiers.to_h { |t| [t, 0] }
            dist['unknown'] = 0

            synapses.each do |s|
              tier = s.blast_radius ? s.blast_radius.upcase : 'unknown'
              if dist.key?(tier)
                dist[tier] += 1
              else
                dist['unknown'] += 1
              end
            end

            dist
          end
        end
      end
    end
  end
end
