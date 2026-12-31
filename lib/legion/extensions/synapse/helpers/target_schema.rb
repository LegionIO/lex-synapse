# frozen_string_literal: true

require 'legion/data/model'
require 'legion/settings/extensions'

module Legion
  module Extensions
    module Synapse
      module Helpers
        module TargetSchema
          def self.resolve(function_id:, **)
            # Standalone Synapse databases need not load the host function catalog.
            return {} unless %w[extension runner function].all? { |name| Array(Legion::Data::Models.loaded_models).include?(name) }

            target = Legion::Data::Model::Function[function_id]
            runner = target&.runner
            extension = runner&.extension
            return {} unless extension

            name = extension.name.delete_prefix('lex-')
            tools = Legion::Settings::Extensions.tools.select do |tool|
              tool[:extension].to_s.delete_prefix('lex-') == name && tool[:runner] == runner.name &&
                (tool[:function] == target.name || tool[:name] == "legion-#{name}-#{runner.name}-#{target.name}")
            end
            schemas = tools.map { |tool| tool[:input_schema] }.reject(&:empty?).uniq
            return schemas.first if schemas.one?
            return {} if schemas.size > 1

            signature_schema(args: target.args)
          end

          def self.signature_schema(args:, **)
            parameters = args.is_a?(String) ? Legion::JSON.load(args) : args
            # Lex registration stores names mapped to parameter kinds. Older
            # entries retain the [kind, name] pairs from Method#parameters.
            parameters = parameters.map { |name, kind| [kind, name] } if parameters.is_a?(Hash)
            return {} unless parameters.is_a?(Array) && parameters.all?(Array)

            keywords = parameters.select { |kind, name| %w[key keyreq].include?(kind.to_s) && name }
            { type: 'object', properties: keywords.to_h { |_, name| [name.to_sym, {}] },
              required: keywords.filter_map { |kind, name| name.to_s if kind.to_s == 'keyreq' } }
          end
        end
      end
    end
  end
end
