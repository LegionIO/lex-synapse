# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Dream
          include Legion::Logging::Helper
          include Legion::Settings::Helper

          def dream_replay(synapse_id: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapses = if synapse_id
                         s = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
                         s ? [s] : []
                       else
                         Legion::Extensions::Synapse::Data::Model::Synapse.where { version > 1 }.all
                       end

            log.debug { "dream_replay synapse_id=#{synapse_id} candidates=#{synapses.size}" }
            replays = synapses.map { |s| replay_mutations(s) }

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("dream_replay replayed=#{replays.size} duration_ms=#{elapsed}")
            {
              success: true,
              replays: replays,
              count:   replays.size
            }
          end

          def dream_simulate(synapse_id:, mutation_type:, changes:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
            unless synapse
              log.warn("#{__method__} rejected synapse_id=#{synapse_id} reason=not_found")
              return { success: false, error: 'synapse not found' }
            end

            log.debug { "dream_simulate synapse_id=#{synapse_id} mutation_type=#{mutation_type}" }
            before = snapshot_state(synapse)
            simulated = apply_simulated_changes(before, mutation_type, changes)
            simulated_confidence = Legion::Extensions::Synapse::Helpers::Confidence.adjust(
              confidence: simulated[:confidence] || synapse.confidence,
              event:      :success
            )
            simulated_mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: simulated_confidence)

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("dream_simulate synapse_id=#{synapse_id} confidence=#{simulated_confidence} mode=#{simulated_mode} " \
                     "recommendation=#{simulated_confidence > synapse.confidence ? :apply : :skip} duration_ms=#{elapsed}")
            {
              success:              true,
              synapse_id:           synapse.id,
              before:               before,
              simulated:            simulated,
              simulated_confidence: simulated_confidence,
              simulated_mode:       simulated_mode,
              recommendation:       simulated_confidence > synapse.confidence ? :apply : :skip
            }
          end

          private

          def replay_mutations(synapse)
            mutations = Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: synapse.id).order(:version).all
            threshold = settings[:confidence][:replay_trend_threshold]
            Legion::Extensions::Synapse::Helpers::Confidence.validate_score!(name: :replay_trend_threshold, value: threshold)
            timeline = mutations.map do |m|
              {
                version:       m.version,
                mutation_type: m.mutation_type,
                trigger:       m.trigger,
                outcome:       m.outcome,
                created_at:    m.created_at
              }
            end

            {
              synapse_id:      synapse.id,
              current_version: synapse.version,
              origin:          synapse.origin,
              confidence:      synapse.confidence,
              mutation_count:  mutations.size,
              timeline:        timeline,
              reverts:         mutations.count { |m| m.outcome == 'reverted' },
              net_trend:       synapse.confidence >= threshold ? :improving : :declining
            }
          end

          def snapshot_state(synapse)
            {
              attention:        synapse.attention,
              transform:        synapse.transform,
              routing_strategy: synapse.routing_strategy,
              confidence:       synapse.confidence,
              status:           synapse.status
            }
          end

          def apply_simulated_changes(state, mutation_type, changes)
            simulated = state.dup
            case mutation_type
            when 'attention_adjusted'
              simulated[:attention] = changes[:attention] if changes[:attention]
            when 'transform_adjusted'
              simulated[:transform] = changes[:transform] if changes[:transform]
            when 'route_changed'
              simulated[:routing_strategy] = changes[:routing_strategy] if changes[:routing_strategy]
            when 'confidence_changed'
              simulated[:confidence] = changes[:confidence] if changes[:confidence]
            end
            simulated
          end
        end
      end
    end
  end
end
