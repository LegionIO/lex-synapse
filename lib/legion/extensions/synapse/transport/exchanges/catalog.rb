# frozen_string_literal: true

require 'legion/transport'

module Legion
  module Extensions
    module Synapse
      module Transport
        module Exchanges
          # The default extension record used by Tasker and Scheduler.
          class Catalog < Legion::Transport::Exchange
            def exchange_name(**) = 'synapse'
          end
        end
      end
    end
  end
end
