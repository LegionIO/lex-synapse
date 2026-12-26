# frozen_string_literal: true

require 'legion/extensions/synapse/settings'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Proposals
          extend Legion::Settings::Helper

          VALID_PROPOSAL_TYPES = %w[llm_transform attention_mutation transform_mutation route_change workflow_review issue_reference].freeze
          VALID_TRIGGERS = %w[reactive proactive].freeze
          VALID_STATUSES = %w[pending challenging challenged approved rejected applied expired auto_accepted auto_rejected].freeze

          def self.reactive?(**)
            proposals = settings[:proposals]
            proposals[:enabled] == true && proposals[:reactive] == true
          end

          def self.proactive?(**)
            proposals = settings[:proposals]
            proposals[:enabled] == true && proposals[:proactive] == true
          end
        end
      end
    end
  end
end
