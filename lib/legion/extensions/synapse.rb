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
