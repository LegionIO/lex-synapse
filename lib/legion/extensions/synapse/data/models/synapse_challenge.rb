# frozen_string_literal: true

require 'sequel'

module Legion
  module Data
    module Model
      module Synapse
        class SynapseChallenge < Sequel::Model
          many_to_one :proposal, class: 'Legion::Data::Model::Synapse::SynapseProposal', key: :proposal_id
        end
      end
    end
  end
end
