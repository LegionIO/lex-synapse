# frozen_string_literal: true

module Legion
  module CLI
    module Connection
      class << self
        def with_shared_data(**)
          yield
        end
      end
    end
  end
end
