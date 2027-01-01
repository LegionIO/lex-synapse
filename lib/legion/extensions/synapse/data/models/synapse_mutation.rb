# frozen_string_literal: true

require 'sequel'

module Legion
  module Extensions
    module Synapse
      module Data
        module Model
          class SynapseMutation < Sequel::Model
            many_to_one :synapse, class: 'Legion::Extensions::Synapse::Data::Model::Synapse', key: :synapse_id

            def self.instant(value:, **)
              return value if value.nil? || db.database_type != :postgres

              Sequel.cast(value, :timestamptz)
            end
          end
        end
      end
    end
  end
end
