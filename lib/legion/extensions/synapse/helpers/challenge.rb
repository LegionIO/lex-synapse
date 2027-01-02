# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/synapse/settings'
require 'legion/extensions/synapse/data'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module Challenge
          extend Legion::Settings::Helper
          extend Legion::Logging::Helper

          VALID_VERDICTS = %w[support challenge abstain].freeze
          VALID_CHALLENGER_TYPES = %w[conflict llm workflow issue_reference].freeze
          VALID_OUTCOMES = %w[correct incorrect].freeze
          VALID_CHALLENGE_STATES = %w[challenging challenged deferred review_only].freeze

          def self.blast_multiplier_for(blast_radius_tier:, **)
            tier = blast_radius_tier.to_s.upcase
            key = %w[LOW MED HIGH CRITICAL].include?(tier) ? tier.downcase.to_sym : :unknown
            log.debug { "blast_multiplier_for tier=#{tier} selected=#{key}" }
            settings[:blast_radius][:multipliers][key]
          end

          def self.requires_llm_review?(blast_radius_tier:, **)
            tier = blast_radius_tier.to_s.upcase
            required = %w[HIGH CRITICAL].include?(tier)
            log.debug { "requires_llm_review tier=#{tier} required=#{required}" }
            required
          end

          def self.pending_reviews(limit: nil, **)
            raise ArgumentError, 'limit must be a positive integer' unless limit.nil? || (limit.is_a?(Integer) && limit.positive?)

            pending = due_reviews(now: Time.now).order(Sequel.case({ { challenge_state: nil } => 0 }, 1), Sequel.asc(:id))
            rows = limit ? pending.limit(limit).all : pending.all
            log.debug { "pending_challenges due=#{rows.size}" }
            rows
          end

          def self.due_reviews(now:, **)
            # Older interrupted claims have no deadline. Allow one full review
            # interval before recovering them.
            timeout = settings[:challenge][:review_timeout_seconds]
            unless timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
              raise ArgumentError,
                    'review_timeout_seconds must be positive'
            end

            due = Sequel.|({ next_review_at: nil }, Sequel[:next_review_at] <= now)
            available = Sequel.|({ challenge_state: nil }, { challenge_state: 'deferred' })
            interrupted = Sequel.&({ challenge_state: 'challenging' },
                                   Sequel.|(Sequel.~(next_review_at: nil), Sequel[:created_at] < now - timeout))
            Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(status: 'pending').where(due).where(Sequel.|(available, interrupted))
          end

          def self.above_impact_threshold?(impact_score:, **)
            impact_score >= settings[:challenge][:impact_threshold]
          end
        end
      end
    end
  end
end
