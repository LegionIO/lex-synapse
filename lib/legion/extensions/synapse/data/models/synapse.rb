# frozen_string_literal: true

require 'sequel'

module Legion
  module Extensions
    module Synapse
      module Data
        module Model
          class Synapse < Sequel::Model
            one_to_many :mutations, class: 'Legion::Extensions::Synapse::Data::Model::SynapseMutation', key: :synapse_id
            one_to_many :signals, class: 'Legion::Extensions::Synapse::Data::Model::SynapseSignal', key: :synapse_id
            one_to_many :proposals, class: 'Legion::Extensions::Synapse::Data::Model::SynapseProposal', key: :synapse_id
          end
        end
      end
    end
  end
end
