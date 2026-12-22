# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/transformer/client'

require 'legion/extensions/synapse/runners/challenge'

module Legion
  module Extensions
    module Synapse
      module Actor
        class Challenge < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Runners::Challenge

          def args
            { transformer_client: Legion::Extensions::Transformer::Client.new }
          end

          def runner_class = self.class

          def runner_function
            'run_challenge_cycle'
          end

          def time
            interval = settings[:challenge][:interval_seconds]
            unless interval.is_a?(Numeric) && interval.real? && interval.finite? && interval.positive?
              log.warn("run_challenge_cycle invalid interval_seconds=#{interval}")
              raise ArgumentError, 'extensions.synapse.challenge.interval_seconds must be positive'
            end

            log.debug { "run_challenge_cycle interval_seconds=#{interval}" }
            interval
          end

          def use_runner?
            false
          end

          def check_subtask?
            false
          end

          def generate_task?
            false
          end
        end
      end
    end
  end
end
