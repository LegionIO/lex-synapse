# frozen_string_literal: true

require 'legion/transport'
require 'legion/transport/exchanges/task'

module Legion
  module Extensions
    module Synapse
      module Transport
        module Messages
          class Signal < Legion::Transport::Message
            def routing_key(**)
              'synapse.signal'
            end

            def exchange(**)
              Legion::Transport::Exchanges::Task
            end
          end
        end
      end
    end
  end
end
