# frozen_string_literal: true

require 'sequel'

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
          end
        end
      end
    end
  end
end
