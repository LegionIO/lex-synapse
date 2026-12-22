# frozen_string_literal: true

module Legion
  module Extensions
    module Synapse
      module Helpers
        # Tool discovery checks both the runner and each function. Keep this
        # policy inherited so it cannot be registered as a job itself.
        module ReportingTools
          def mcp_tools?(**) = true
        end
      end
    end
  end
end
