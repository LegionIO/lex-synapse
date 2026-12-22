# frozen_string_literal: true

require 'legion/transport'

module Legion
  module Extensions
    module Synapse
      module Transport
        module Exchanges
          class Synapse < Legion::Transport::Exchange
            def exchange_name(**) = 'lex.synapse'
          end
        end
      end
    end
  end
end
