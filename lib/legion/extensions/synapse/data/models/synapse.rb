# frozen_string_literal: true

require 'sequel'

module Legion
  module Data
    module Model
      module Synapse
        class Synapse < Sequel::Model
          one_to_many :mutations, class: 'Legion::Data::Model::Synapse::SynapseMutation', key: :synapse_id
          one_to_many :signals, class: 'Legion::Data::Model::Synapse::SynapseSignal', key: :synapse_id
          one_to_many :proposals, class: 'Legion::Data::Model::Synapse::SynapseProposal', key: :synapse_id
        end
      end
    end
  end
end
