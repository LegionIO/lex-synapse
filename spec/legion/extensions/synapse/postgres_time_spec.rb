# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/actors/decay'
require 'legion/extensions/synapse/client'

RSpec.describe Legion::Extensions::Synapse::Actor::Decay, 'PostgreSQL time' do
  let(:actor) { described_class.allocate }
  let(:routes) { Legion::Extensions::Synapse::Data::Model::Synapse }
  let(:signals) { Legion::Extensions::Synapse::Data::Model::SynapseSignal }

  context 'when generating the route query' do
    let(:postgres) { Sequel.mock(host: :postgres, server_version: 140_000, numrows: 1) }
    let(:start) { Time.new(2024, 3, 10, 1, 30, 0, '-06:00') }
    let(:observed) { Time.new(2024, 3, 10, 3, 30, 0, '-05:00') }

    around do |example|
      original = [routes, signals].to_h { |model| [model, model.dataset] }
      original.each { |model, dataset| model.set_dataset(postgres.dataset.clone(dataset.opts)) }
      postgres.sqls
      example.run
    ensure
      original&.each { |model, dataset| model.set_dataset(dataset) }
      postgres.disconnect
    end

    def snapshot(checkpoint: nil, latest: start, database_now: observed)
      { id: 1, confidence: 0.62, created_at: start - 86_400, last_decay_at: checkpoint,
        latest_signal: latest, database_now: database_now }
    end

    it 'projects instants, charges a single elapsed spring hour and guards the old checkpoint without locking' do
      postgres.fetch = [snapshot]
      expect(actor.action(now: observed + 39_600)).to eq(decayed: 1)
      reads, updates = postgres.sqls.partition { |sql| sql.start_with?('SELECT') }
      expect(reads.size).to eq(1)
      expect(reads.first).to include('CURRENT_TIMESTAMP', 'AS timestamptz', 'synapse_signals', 'latest_signal')
      expect(reads.first).not_to include('FOR UPDATE')
      expect(updates.size).to eq(1)
      expect(updates.first).to include('0.998', 'NOT (EXISTS', 'IS NULL', 'AS timestamp)', 'AS timestamptz)')
    end

    it 'preserves future checkpoints and fresh receipts without a query per route' do
      postgres.fetch = [snapshot(checkpoint: observed + 3600), snapshot(latest: observed - 1), snapshot(database_now: start + 3599)]
      expect(actor.log).to receive(:warn).with('decay deferred synapse_id=1 reason=future_checkpoint ahead_seconds=3600')
      expect(actor.action(now: observed + 39_600)).to eq(decayed: 0)
      expect(postgres.sqls).to contain_exactly(a_string_including('SELECT', 'latest_signal'))
    end

    it 'keeps the observation offset in PostgreSQL and leaves missing dates absent' do
      expect(postgres.literal(signals.instant(value: start))).to include('AS timestamptz', '-0600')
      expect(signals.instant(value: nil)).to be_nil
    end
  end
end
