# frozen_string_literal: true

require 'sequel'

module Legion
  module Data
    module Model
      module Synapse
        class SynapseProposal < Sequel::Model
          many_to_one :synapse, class: 'Legion::Data::Model::Synapse::Synapse', key: :synapse_id

          def self.instant(value:, **)
            return value if value.nil? || db.database_type != :postgres

            Sequel.cast(value, :timestamptz)
          end
        end
      end
    end
  end
end
