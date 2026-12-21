# frozen_string_literal: true

require 'legion/transport'

module Legion
  module Extensions
    module Synapse
      module Transport
        module Queues
          class Pain < Legion::Transport::Queue
            def queue_name(**)
              'synapse.pain'
            end
          end
        end
      end
    end
  end
end
