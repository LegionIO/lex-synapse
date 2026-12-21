# frozen_string_literal: true

require 'sequel'

module Legion
  module Data
    module Model
      module Synapse
        class SynapseProposal < Sequel::Model
          many_to_one :synapse, class: 'Legion::Data::Model::Synapse::Synapse', key: :synapse_id
        end
      end
    end
  end
end
