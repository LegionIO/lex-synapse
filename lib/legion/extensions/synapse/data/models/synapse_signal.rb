# frozen_string_literal: true

require 'sequel'

module Legion
  module Data
    module Model
      module Synapse
        class SynapseSignal < Sequel::Model
          NEUTRAL_OUTCOMES = %w[skipped cancelled expired blocked].freeze

          many_to_one :synapse, class: 'Legion::Data::Model::Synapse::Synapse', key: :synapse_id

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
