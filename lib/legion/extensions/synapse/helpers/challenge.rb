# frozen_string_literal: true

require 'legion/extensions/synapse/settings'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Challenge
          extend Legion::Settings::Helper

          VALID_VERDICTS = %w[support challenge abstain].freeze
          VALID_CHALLENGER_TYPES = %w[conflict llm workflow issue_reference].freeze
          VALID_OUTCOMES = %w[correct incorrect].freeze
          VALID_CHALLENGE_STATES = %w[challenging challenged deferred review_only].freeze

          def self.above_impact_threshold?(impact_score:, **)
            impact_score >= settings[:challenge][:impact_threshold]
          end
        end
      end
    end
  end
end
