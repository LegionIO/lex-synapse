# frozen_string_literal: true

require 'legion/data/helper'

module Legion
  module Extensions
    module Synapse
      module Data
        # Standalone clients may load before Data connects. The host discovers
        # these same model files after running the extension migrations.
        module Model
          autoload :Synapse, 'legion/extensions/synapse/data/models/synapse'
          autoload :SynapseChallenge, 'legion/extensions/synapse/data/models/synapse_challenge'
          autoload :SynapseMutation, 'legion/extensions/synapse/data/models/synapse_mutation'
          autoload :SynapseProposal, 'legion/extensions/synapse/data/models/synapse_proposal'
          autoload :SynapseSignal, 'legion/extensions/synapse/data/models/synapse_signal'
        end
      end
    end
  end
end
