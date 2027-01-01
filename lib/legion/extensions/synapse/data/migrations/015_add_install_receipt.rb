# frozen_string_literal: true

Sequel.migration do
  change do
    alter_table(:synapses) do
      add_column :install_receipt, String, text: true, null: true
    end
  end
end
