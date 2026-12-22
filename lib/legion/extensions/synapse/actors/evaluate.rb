# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Extensions
    module Synapse
      module Actor
        class Evaluate < Legion::Extensions::Actors::Subscription
          include Legion::Logging::Helper

          def runner_function
            log.debug('subscription selected evaluate')
            'evaluate'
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
