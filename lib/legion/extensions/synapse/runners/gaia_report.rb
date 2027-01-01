# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/reporting_tools'
require 'legion/extensions/synapse/helpers/workflow_review'

module Legion
  module Extensions
    module Synapse
      module Runners
        module GaiaReport
          include Legion::Logging::Helper
          include Legion::Settings::Helper
          extend Legion::Extensions::Synapse::Helpers::ReportingTools

          # These aggregate reports work without the optional host tool DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :gaia_summary,
                       desc: 'Summarize routing health, confidence and blast radius across synapses.',
                       remote_invocable: true, mcp_exposed: true, idempotent: true,
                       inputs: {},
                       outputs: { success: { type: :boolean }, total_synapses: { type: :integer }, active_count: { type: :integer },
                                  dampened_count: { type: :integer }, observing_count: { type: :integer }, elevated_pain_count: { type: :integer },
                                  avg_confidence: { type: :number }, emergent_candidates: { type: :integer }, health_score: { type: :number },
                                  blast_distribution: { type: :object } }
            definition :gaia_reflection,
                       desc: 'Inspect shared workflow outcomes, unresolved deliveries and pending route reviews from the last hour.',
                       remote_invocable: true, mcp_exposed: true, idempotent: true,
                       inputs: {},
                       outputs: { success: { type: :boolean }, summary: { type: :object }, mutations_1h: { type: :integer },
                                  mutation_types: { type: :object }, mutation_triggers: { type: :object },
                                  workflow_outcomes_1h: { type: :array }, pending_reviews: { type: :array } }
            definition :review_workflow,
                       desc: 'Check a registered workflow for repeated technical failures and verified recoveries.',
                       remote_invocable: true, mcp_exposed: false, idempotent: true,
                       inputs: { status: { type: :string, required: true }, task_id: { type: :integer, required: true },
                                 parent_id: { type: :integer, required: true }, master_id: { type: :integer, required: false },
                                 tenant_id: { type: :string, required: false } },
                       outputs: { success: { type: :boolean }, measured: { type: :boolean, required: false },
                                  checks: { type: :array, required: false }, recoveries: { type: :array, required: false },
                                  through_signal_id: { type: :integer, required: false },
                                  status: { type: :string, required: false }, reason: { type: :string, required: false } }
          end

          def review_workflow(status:, task_id:, parent_id:, master_id: nil, **context)
            Legion::Extensions::Synapse::Helpers::WorkflowReview.new.review(
              status: status, task_id: task_id, parent_id: parent_id, master_id: master_id, **context.slice(:tenant_id, :attempt_id, :execution_token)
            )
          end

          def gaia_summary(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapses = Legion::Extensions::Synapse::Data::Model::Synapse.all
            active = synapses.select { |s| s.status == 'active' }
            dampened = synapses.select { |s| s.status == 'dampened' }
            observing = synapses.select { |s| s.status == 'observing' }

            pain_threshold = settings[:confidence][:elevated_pain_threshold]
            Legion::Extensions::Synapse::Helpers::Confidence.validate_score!(name: :elevated_pain_threshold, value: pain_threshold)
            log.debug { "gaia_summary synapses=#{synapses.size} pain_threshold=#{pain_threshold}" }
            elevated_pain = active.select { |s| s.confidence < pain_threshold }

            summary = {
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
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("gaia_summary active=#{active.size} dampened=#{dampened.size} observing=#{observing.size} " \
                     "elevated_pain=#{elevated_pain.size} health=#{summary[:health_score]} duration_ms=#{elapsed}")
            summary
          end

          def gaia_reflection(**)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            summary = gaia_summary
            cutoff = Time.now - 3600
            limit = settings[:proposals][:routing_sample_limit]
            recent_mutations = Legion::Extensions::Synapse::Data::Model::SynapseMutation
                               .where { created_at >= cutoff }
                               .all

            reflection = {
              success:              true,
              summary:              summary,
              mutations_1h:         recent_mutations.size,
              mutation_types:       recent_mutations.map(&:mutation_type).tally,
              mutation_triggers:    recent_mutations.map(&:trigger).tally,
              workflow_outcomes_1h: workflow_outcomes(cutoff: cutoff, limit: limit),
              pending_reviews:      pending_reviews(limit: limit)
            }
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("gaia_reflection mutations_1h=#{recent_mutations.size} duration_ms=#{elapsed}")
            reflection
          end

          private

          def workflow_outcomes(cutoff:, limit:)
            return [] unless limit.positive?

            model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
            start = model.instant(value: cutoff)
            signals = model.where { created_at >= start }.reverse_order(:id).limit(limit)
                           .select(:synapse_id, :task_id, :passed_attention, :transform_success,
                                   :downstream_outcome, :target_runner_class, :target_function)
            targets = signals.all.group_by { |row| [row.synapse_id, row.target_runner_class, row.target_function] }
            targets.map do |(id, runner, function), rows|
              counts = rows.map { |row| outcome_kind(row: row) }.tally
              { synapse_id: id, runner: runner, function: function, signals: rows.size, outcomes: counts }.compact
            end
          end

          def outcome_kind(row:)
            return row.downstream_outcome.to_sym if row.downstream_outcome
            return :pending if row.task_id
            return :unconfirmed if row.transform_success

            row.passed_attention ? :transform_failed : :filtered
          end

          def pending_reviews(limit:)
            return [] unless limit.positive?

            Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(status: 'pending', challenge_state: %w[review_only challenged deferred])
                                                                     .reverse_order(:id).limit(limit)
                                                                     .select(:id, :synapse_id, :proposal_type, :trigger, :challenge_state).map(&:values)
          end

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
