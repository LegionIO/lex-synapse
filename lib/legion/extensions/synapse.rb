# frozen_string_literal: true

require 'legion/extensions/synapse/version'
require_relative 'synapse/client'
require 'legion/extensions/synapse/integration'

module Legion
  module Extensions
    module Synapse
      extend Legion::Extensions::Core if Legion::Extensions.const_defined? :Core, false

      def self.transport_required? = false
      def self.skills_required? = false
      def self.remote_invocable? = false
      def self.mcp_tools? = false
      def self.mcp_tools_deferred? = false
      def self.sticky_tools? = false

      def self.data_required?
        true
      end

      def data_required?
        true
      end
    end
  end
end
