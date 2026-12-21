# frozen_string_literal: true

require 'legion/data/helper'

module Legion
  module Data
    module Model
      # A standalone confidence client can be required before Data connects.
      # The host loads these models after running the extension migrations.
      module Synapse
        autoload :Synapse, 'legion/extensions/synapse/data/models/synapse'
        autoload :SynapseChallenge, 'legion/extensions/synapse/data/models/synapse_challenge'
        autoload :SynapseMutation, 'legion/extensions/synapse/data/models/synapse_mutation'
        autoload :SynapseProposal, 'legion/extensions/synapse/data/models/synapse_proposal'
        autoload :SynapseSignal, 'legion/extensions/synapse/data/models/synapse_signal'
      end
    end
  end

  module Extensions
    module Synapse
      module Data
        # Legion::Extensions::Data.build asks the extension for its model namespace.
        def self.models_class(**) = Legion::Data::Model::Synapse
      end
    end
  end
end
