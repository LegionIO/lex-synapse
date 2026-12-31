# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/actors/decay'
require 'legion/extensions/synapse/client'

# Optional local integration check. Only temporary tables are visible to the
# example, and each transaction is rolled back before the socket closes.
if ENV.key?('SYNAPSE_TEST_PG_SOCKET')
  RSpec.describe Legion::Extensions::Synapse::Actor::Decay, 'on PostgreSQL' do
    let(:database) do
      socket = File.realpath(ENV.fetch('SYNAPSE_TEST_PG_SOCKET'))
      permissions = File.stat(socket)
      raise 'Use a private test socket directory' unless permissions.directory? && permissions.owned? && permissions.mode.nobits?(0o077)

      Sequel.connect(adapter: :postgres, host: socket, port: Integer(ENV.fetch('SYNAPSE_TEST_PG_PORT', '5432')),
                     user: 'fixture', database: 'postgres', max_connections: 1, connect_timeout: 3)
    end
    let(:routes) { Legion::Extensions::Synapse::Data::Model::Synapse }
    let(:signals) { Legion::Extensions::Synapse::Data::Model::SynapseSignal }
    let(:mutations) { Legion::Extensions::Synapse::Data::Model::SynapseMutation }
    let(:actor) { described_class.allocate }

    around do |example|
      original = [routes, signals, mutations].to_h { |model| [model, model.dataset] }
      database.transaction(rollback: :always) do
        raise 'Expected a local test connection' unless database.get(Sequel.function(:inet_server_addr)).nil?

        database.run("SET LOCAL TIME ZONE 'America/Chicago'")
        database.run('SET LOCAL search_path TO pg_temp')
        create_test_tables
        original.each { |model, dataset| model.set_dataset(database.dataset.clone(dataset.opts)) }
        example.run
      end
    ensure
      original&.each { |model, dataset| model.set_dataset(dataset) }
      database.disconnect
    end

    def create_test_tables
      database.create_table(routes.table_name, temp: true) do
        primary_key :id
        String :status, default: 'active'
        Float :confidence, default: 0.6
        Integer :consecutive_successes, default: 0
        DateTime :created_at, default: Sequel::CURRENT_TIMESTAMP
        DateTime :last_decay_at
      end
      database.create_table(signals.table_name, temp: true) do
        primary_key :id
        Integer :synapse_id
        DateTime :created_at, default: Sequel::CURRENT_TIMESTAMP
        TrueClass :passed_attention
        TrueClass :transform_success
        TrueClass :success_credit_pending
        Integer :latency_ms
      end
      database.create_table(mutations.table_name, temp: true) do
        primary_key :id
        Integer :synapse_id
        Integer :version
        DateTime :created_at
        String :mutation_type
        String :before_state
        String :after_state
        String :trigger
        String :outcome
      end
    end

    def active_at(instant)
      routes.create(created_at: Sequel.cast(instant, :timestamptz))
    end

    it 'preserves a newly earned score when the sender uses another time zone' do
      instant = Time.new(2024, 1, 10, 6, 30, 0, '-07:00')
      row = active_at(instant - 86_400)
      allow(Time).to receive(:now).and_return(instant)
      evaluation = Legion::Extensions::Synapse::Client.new.evaluate(synapse_id: row.id)
      expect(evaluation[:success]).to be(true)
      expect(signals.where(synapse_id: row.id).get(Sequel.cast(:created_at, :timestamptz))).to eq(instant)
      expect(row.refresh.confidence).to eq(0.62)

      expect(actor.action(now: instant.getutc + 3599)).to eq(decayed: 0)
      expect(row.refresh.confidence).to eq(0.62)
      expect(actor.action(now: instant.getutc + 3600)).to eq(decayed: 1)
      expect(described_class.allocate.action(now: instant.getlocal('+05:30') + 3600)).to eq(decayed: 0)
      expect(row.refresh.confidence).to be_within(1e-10).of(0.62 * 0.998)
      expect(row.consecutive_successes).to eq(1)
    end

    it 'charges one elapsed hour through the spring gap' do
      origin = Time.utc(2024, 3, 10, 7, 30)
      row = active_at(origin)
      expect(actor.action(now: origin + 3600)).to eq(decayed: 1)
      expect(row.refresh.confidence).to be_within(1e-10).of(0.6 * 0.998)
      expect(routes.get(Sequel.cast(:last_decay_at, :timestamptz))).to eq(origin + 3600)
    end

    it 'avoids losing an offset at the first repeated hour and catches up once on the second' do
      origin = Time.utc(2024, 11, 3, 5, 30)
      row = active_at(origin)
      expect(actor.action(now: origin + 3600)).to eq(decayed: 0)
      expect(row.refresh.last_decay_at).to be_nil
      expect(actor.action(now: origin + 7200)).to eq(decayed: 1)
      expect(described_class.allocate.action(now: origin + 7200)).to eq(decayed: 0)
      expect(row.refresh.confidence).to be_within(1e-10).of(0.6 * (0.998**2))
      expect(routes.get(Sequel.cast(:last_decay_at, :timestamptz))).to eq(origin + 7200)
    end

    it 'caps a fast application clock and never rewrites an existing future checkpoint' do
      now = database.get(Sequel::CURRENT_TIMESTAMP)
      row = active_at(now - 60)
      expect(actor.action(now: now + 39_600)).to eq(decayed: 0)
      row.update(last_decay_at: Sequel.cast(now + 7200, :timestamptz))
      expect(actor.action(now: now + 39_600)).to eq(decayed: 0)
      expect(routes.get(Sequel.cast(:last_decay_at, :timestamptz))).to eq(now + 7200)
      expect(row.refresh.confidence).to eq(0.6)
    end
    it 'keeps mutation and signal windows comparable across worker time zones' do
      origin = Time.utc(2024, 6, 10, 14, 0)
      row = active_at(origin - 86_400)
      allow(Time).to receive(:now).and_return(origin)
      expect(Legion::Extensions::Synapse::Client.new.evaluate(synapse_id: row.id)[:success]).to be(true)

      allow(Time).to receive(:now).and_return(origin.getlocal('+05:30') + 30)
      expect(Legion::Extensions::Synapse::Client.new.mutate(
               synapse_id: row.id, mutation_type: 'confidence_changed', changes: { confidence: 0.55 }, trigger: 'manual'
             )).to include(success: true)

      expect(mutations.join(:synapse_signals, synapse_id: mutations[:synapse_id])
                       .where(Sequel[:synapse_mutations][:created_at] > Sequel[:synapse_signals][:created_at]).count).to eq(1)
    end
  end
end
