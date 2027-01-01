# frozen_string_literal: true

module Legion
  module CLI
    module Output
      class Formatter
        attr_reader :json_mode

        def initialize(json:, **)
          @json_mode = json
        end

        def json(value)
          value
        end
      end
    end
  end
end
