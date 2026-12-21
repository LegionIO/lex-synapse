# frozen_string_literal: true

require 'legion/extensions/synapse/settings'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Challenge
          extend Legion::Settings::Helper

          VALID_VERDICTS = %w[support challenge abstain].freeze
          VALID_CHALLENGER_TYPES = %w[conflict llm].freeze
          VALID_OUTCOMES = %w[correct incorrect].freeze
          VALID_CHALLENGE_STATES = %w[challenging challenged deferred].freeze

          IMPACT_WEIGHTS = {
            'llm_transform'      => 0.7,
            'transform_mutation' => 0.5,
            'attention_mutation' => 0.6,
            'route_change'       => 0.8
          }.freeze

          def self.above_impact_threshold?(impact_score:, **)
            impact_score >= settings[:challenge][:impact_threshold]
          end
        end
      end
    end
  end
end
