# frozen_string_literal: true

require 'legion/transport'
require 'legion/transport/exchanges/task'

module Legion
  module Extensions
    module Synapse
      module Transport
        # The optional host supplies the transport builder during activation.
        extend Legion::Extensions::Transport if defined?(Legion::Extensions::Transport)

        SUBSCRIPTIONS = %w[dream evaluate gaia_report mutate pain promote report retrieve revert].freeze

        # With two exchanges the host cannot infer the queue bindings. Its
        # remote API and the task catalog address the same runners differently.
        def self.e_to_q(**)
          SUBSCRIPTIONS.flat_map do |runner|
            [
              { from: 'synapse', to: runner, routing_key: "lex.synapse.runners.#{runner}.#" },
              { from: 'catalog', to: runner, routing_key: "synapse.#{runner}.#" }
            ]
          end
        end

        def self.additional_e_to_q(**)
          [
            { from: Legion::Transport::Exchanges::Task, to: 'evaluate', routing_key: 'synapse.evaluate' },
            { from: Legion::Transport::Exchanges::Task, to: 'evaluate', routing_key: 'synapse.signal' },
            { from: Legion::Transport::Exchanges::Task, to: 'pain', routing_key: 'synapse.pain' },
            { from: Legion::Transport::Exchanges::Task, to: 'pain', routing_key: 'task.failed' },
            # The previous primary exchange inherited the shared task name.
            { from: Legion::Transport::Exchanges::Task, to: 'evaluate', routing_key: 'lex.synapse.runners.evaluate.#' },
            { from: Legion::Transport::Exchanges::Task, to: 'pain', routing_key: 'lex.synapse.runners.pain.#' },
            # The old short name resolved to the extension-local lex.synapse.task.
            { from: 'task', to: 'pain', routing_key: 'task.failed' }
          ]
        end
      end
    end
  end
end
