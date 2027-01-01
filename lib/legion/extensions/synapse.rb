# frozen_string_literal: true

require 'legion/extensions/synapse/version'
require 'legion/extensions/synapse/settings'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/integration'

module Legion
  module Extensions
    module Synapse
      # Standalone clients do not load the LegionIO host.
      extend Legion::Extensions::Core if Legion::Extensions.const_defined?(:Core, false)

      def self.data_required?(**) = true
      def self.transport_required?(**) = true
      def self.remote_invocable?(**) = true
      def self.mcp_tools?(**) = false
      def self.mcp_tools_deferred?(**) = true

      def data_required?(**) = true
    end
  end
end

# The host keeps the legacy command binding until coordinated extraction.
# Standalone clients do not load the optional host CLI.
if defined?(Legion::CLI::Main)
  require 'legion/extensions/synapse/cli/gaia_review'
  Legion::CLI.register_library_commands(
    gem_name: 'lex-synapse',
    commands: [{ path: %w[workflow gaia-review], command_class: Legion::Extensions::Synapse::CLI::GaiaReview,
                 description: 'Inspect or enable the ready-goal review through Tasker and Synapse' }]
  )
end
