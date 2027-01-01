# frozen_string_literal: true

require 'sequel'
require 'digest'
require 'legion/json'

module Legion
  module Extensions
    module Synapse
      module Data
        module Model
          class SynapseSignal < Sequel::Model
            NEUTRAL_OUTCOMES = %w[skipped cancelled expired blocked].freeze

            many_to_one :synapse, class: 'Legion::Extensions::Synapse::Data::Model::Synapse', key: :synapse_id

            # These columns store PostgreSQL session wall time. Make the instant
            # explicit at both boundaries so worker-local offsets cannot change it.
            def self.instant(value:, **)
              return value if value.nil? || db.database_type != :postgres

              Sequel.cast(value, :timestamptz)
            end

            # A later confirmed result may supersede a skip or cancellation.
            # Only the first confirmed result can claim a confidence change.
            def self.unscored(**)
              where(Sequel.|({ downstream_outcome: nil }, { downstream_outcome: NEUTRAL_OUTCOMES }))
            end

            def self.result_digest(payload:, **)
              Digest::SHA256.hexdigest(Legion::JSON.dump(ordered_result(value: payload)))
            end

            def self.observation_overlap?(synapse_id:, task_id:, signal_id:, **)
              return false unless task_id

              route = Legion::Extensions::Synapse::Data::Model::Synapse[synapse_id]
              return false unless route && !route.values[:observation_binding].nil?

              where(synapse_id: synapse_id, task_id: task_id).exclude(id: signal_id).any?
            end

            def self.ordered_result(value:)
              case value
              when Hash then value.sort_by { |key, _| key.to_s }.to_h { |key, field| [key, ordered_result(value: field)] }
              when Array then value.map { |field| ordered_result(value: field) }
              else value
              end
            end
            private_class_method :ordered_result
          end
        end
      end
    end
  end
end
