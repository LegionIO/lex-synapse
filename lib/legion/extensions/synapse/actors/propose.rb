# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/runners/propose'

module Legion
  module Extensions
    module Synapse
      module Actor
        class Propose < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Runners::Propose

          def runner_class = self.class

          def runner_function
            'propose_proactive'
          end

          def time
            interval = settings[:proposals][:proactive_interval]
            unless interval.is_a?(Numeric) && interval.real? && interval.finite? && interval.positive?
              log.warn("propose_proactive invalid interval_seconds=#{interval}")
              raise ArgumentError, 'extensions.synapse.proposals.proactive_interval must be positive'
            end

            log.debug { "propose_proactive interval_seconds=#{interval}" }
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
