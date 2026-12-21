# frozen_string_literal: true

require 'legion/extensions/synapse/runners/blast_radius'

module Legion
  module Extensions
    module Synapse
      module Actor
        class BlastRadius < Legion::Extensions::Actors::Every
          include Legion::Extensions::Synapse::Runners::BlastRadius

          def runner_class = self.class

          def runner_function
            'compute'
          end

          def time
            interval = settings[:blast_radius][:interval_seconds]
            unless interval.is_a?(Numeric) && interval.real? && interval.finite? && interval.positive?
              raise ArgumentError, 'extensions.synapse.blast_radius.interval_seconds must be positive'
            end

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

          def action(**)
            compute
          end
        end
      end
    end
  end
end
