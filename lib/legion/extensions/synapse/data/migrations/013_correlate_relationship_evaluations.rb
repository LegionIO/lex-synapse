# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:synapse_signals) do
      add_column :evaluation_key, String
      add_column :evaluation_result, String, text: true
      add_index %i[synapse_id evaluation_key], unique: true
    end
  end
end
