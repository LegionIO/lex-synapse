# frozen_string_literal: true

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Dream
          include Legion::Settings::Helper

          def dream_replay(synapse_id: nil, **)
            synapses = if synapse_id
                         s = Legion::Data::Model::Synapse::Synapse[synapse_id]
                         s ? [s] : []
                       else
                         Legion::Data::Model::Synapse::Synapse.where { version > 1 }.all
                       end

            replays = synapses.map { |s| replay_mutations(s) }

            {
              success: true,
              replays: replays,
              count:   replays.size
            }
          end

          def dream_simulate(synapse_id:, mutation_type:, changes:, **)
            synapse = Legion::Data::Model::Synapse::Synapse[synapse_id]
            return { success: false, error: 'synapse not found' } unless synapse

            before = snapshot_state(synapse)
            simulated = apply_simulated_changes(before, mutation_type, changes)
            simulated_confidence = Legion::Extensions::Synapse::Helpers::Confidence.adjust(
              confidence: simulated[:confidence] || synapse.confidence,
              event:      :success
            )
            simulated_mode = Legion::Extensions::Synapse::Helpers::Confidence.autonomy_mode(confidence: simulated_confidence)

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
            mutations = Legion::Data::Model::Synapse::SynapseMutation.where(synapse_id: synapse.id).order(:version).all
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
