# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Synapse evaluation key migration' do
  let(:database) { Sequel.sqlite }
  let(:migrations) { File.expand_path('../../../../../lib/legion/extensions/synapse/data/migrations', __dir__) }

  after { database.disconnect }

  it 'preserves unkeyed history and permits only one decision per synapse and result position' do
    Sequel::Migrator.run(database, migrations, target: 12)
    base = Sequel::Model(database)
    routes = Class.new(base) { set_dataset :synapses }
    before_upgrade = Class.new(base) { set_dataset :synapse_signals }
    routes.insert(id: 51)
    routes.insert(id: 52)
    2.times { before_upgrade.insert(synapse_id: 51, transform_success: true) }

    Sequel::Migrator.run(database, migrations, target: 13)
    signals = Class.new(base) { set_dataset :synapse_signals }
    expect(signals.where(synapse_id: 51, evaluation_key: nil, transform_success: true).count).to eq(2)
    signals.insert(synapse_id: 51, evaluation_key: 'one')
    expect { signals.insert(synapse_id: 51, evaluation_key: 'one') }.to raise_error(Sequel::UniqueConstraintViolation)
    signals.insert(synapse_id: 52, evaluation_key: 'one')
    signals.insert(synapse_id: 51, evaluation_key: 'two')
    signals.insert(synapse_id: 51)
    expect(signals.count).to eq(6)
    Sequel::Migrator.run(database, migrations, target: 12)
    expect(before_upgrade.count).to eq(6)
    expect(database.schema(:synapse_signals).map(&:first)).not_to include(:evaluation_key, :evaluation_result)
  end
end
