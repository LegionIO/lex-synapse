# frozen_string_literal: true

require 'sequel'

module Legion
  module Extensions
    module Synapse
      module Data
        module Model
          class SynapseChallenge < Sequel::Model
            many_to_one :proposal, class: 'Legion::Extensions::Synapse::Data::Model::SynapseProposal', key: :proposal_id
          end
        end
      end
    end
  end
end
