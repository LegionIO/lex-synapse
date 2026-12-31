# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/runners/crystallize'

module Legion
  module Extensions
    module Synapse
      module Actor
        class Crystallize < Legion::Extensions::Actors::Every
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Runners::Crystallize

          def runner_class = self.class

          def runner_function
            'crystallize'
          end

          def time
            interval = settings[:crystallize][:interval_seconds]
            unless interval.is_a?(Numeric) && interval.real? && interval.finite? && interval.positive?
              log.warn("crystallize invalid interval_seconds=#{interval}")
              raise ArgumentError, 'extensions.synapse.crystallize.interval_seconds must be positive'
            end

            log.debug { "crystallize interval_seconds=#{interval}" }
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
