# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/synapse'
require 'legion/extensions/synapse/transport'

require 'legion/extensions/synapse/actors/evaluate'
require 'legion/extensions/synapse/actors/pain'
require 'legion/extensions/synapse/actors/crystallize'
require 'legion/extensions/synapse/actors/homeostasis'
require 'legion/extensions/synapse/actors/decay'
require 'legion/extensions/synapse/actors/propose'
require 'legion/extensions/synapse/actors/challenge'
require 'legion/extensions/synapse/actors/blast_radius'

RSpec.describe 'Synapse Actors' do
  it 'keeps one queue per subscription without turning a periodic runner into a second job' do
    subscriptions = Legion::Extensions::Synapse::Runners.constants(false).filter_map do |name|
      if Legion::Extensions::Synapse::Actor.const_defined?(name, false)
        actor = Legion::Extensions::Synapse::Actor.const_get(name, false)
        next if actor < Legion::Extensions::Actors::Every
      end

      name.to_s.gsub(/([a-z])([A-Z])/, '\1_\2').downcase
    end
    expect(subscriptions).to include('evaluate', 'pain', 'report', 'gaia_report')
    bindings = Legion::Extensions::Synapse::Transport.e_to_q
    expect(bindings.map { |row| row[:to] }.uniq).to match_array(subscriptions)
    subscriptions.each do |runner|
      expect(bindings).to include(
        { from: 'synapse', to: runner, routing_key: "lex.synapse.runners.#{runner}.#" },
        { from: 'catalog', to: runner, routing_key: "synapse.#{runner}.#" }
      )
    end
  end

  describe Legion::Extensions::Synapse::Actor::Evaluate do
    let(:actor) { described_class.allocate }

    it('has runner_function evaluate') { expect(actor.runner_function).to eq('evaluate') }
  end

  describe Legion::Extensions::Synapse::Actor::Pain do
    let(:actor) { described_class.allocate }

    it('has runner_function handle_pain') { expect(actor.runner_function).to eq('handle_pain') }
  end

  describe Legion::Extensions::Synapse::Actor::Crystallize do
    let(:actor) { described_class.allocate }

    it('has runner_function crystallize') { expect(actor.runner_function).to eq('crystallize') }
    it('runs every 300 seconds') { expect(actor.time).to eq(300) }
  end

  describe Legion::Extensions::Synapse::Actor::Homeostasis do
    let(:actor) { described_class.allocate }

    it('returns self.class as runner_class') { expect(actor.runner_class).to eq(described_class) }
    it('runs every 30 seconds') { expect(actor.time).to eq(30) }
    it('does not use runner') { expect(actor.use_runner?).to be false }

    describe '#action' do
      before do
        Legion::Extensions::Synapse::Data::Model::SynapseSignal.each(&:delete)
        Legion::Extensions::Synapse::Data::Model::Synapse.each(&:delete)
      end

      it 'returns empty results when no active synapses exist' do
        result = actor.action
        expect(result).to include(spikes: 0, droughts: 0, updated: 0)
      end

      it 'initializes both lazy models on the first action in a fresh process' do
        script = <<~RUBY
          require 'sequel'
          require 'legion/settings'
          module Legion
            module Extensions
              module Actors
                class Every; end
              end
            end
          end
          require 'legion/extensions/synapse/actors/homeostasis'
          models = Legion::Extensions::Synapse::Data::Model
          abort 'models initialized before connection' unless models.autoload?(:Synapse) && models.autoload?(:SynapseSignal)
          db = Sequel.sqlite
          Sequel.extension :migration
          Sequel::Migrator.run(db, 'lib/legion/extensions/synapse/data/migrations')
          Sequel::Model.db = db
          Legion::Settings.load
          Legion::Settings.loader.settings[:data] = { connected: true }
          synapse = Legion::Extensions::Synapse::Data::Model::Synapse.create(status: 'active', baseline_throughput: 10.0)
          abort 'signals initialized too early' unless models.autoload?(:SynapseSignal)
          result = Legion::Extensions::Synapse::Actor::Homeostasis.allocate.action
          abort result.inspect unless result[:updated] == 1 && result[:droughts] == 1
          abort 'baseline not updated' unless synapse.refresh.baseline_throughput == 9.0
        RUBY
        stdout, stderr, status = Open3.capture3(RbConfig.ruby, '-Ilib', '-e', script)
        expect(status.success?).to be(true), "#{stdout}#{stderr}"
      end

      it 'reports unavailable data when lazy model initialization cannot run' do
        Legion::Settings.with_overlay(data: { connected: false }) do
          expect(Legion::Extensions::Synapse::Data::Model::Synapse).not_to receive(:where)
          expect(actor.action).to eq(status: :skipped, reason: :no_data)
          expect(Legion::Extensions::Synapse::Actor::Decay.allocate.action).to eq(status: :skipped, reason: :no_data)
        end
      end

      context 'with one active synapse and no recent signals' do
        let!(:synapse) do
          Legion::Extensions::Synapse::Data::Model::Synapse.create(
            status: 'active', baseline_throughput: 10.0
          )
        end

        it 'updates the synapse baseline and returns updated count of 1' do
          result = actor.action
          expect(result).to include(updated: 1, spikes: 0)
          synapse.reload
          expect(synapse.baseline_throughput).to be < 10.0
        end

        it 'does not issue a per-synapse signals sub-query (no N+1)' do
          query_log = []
          db = Sequel::Model.db
          logger = Object.new
          logger.define_singleton_method(:info)  { |m| query_log << m }
          logger.define_singleton_method(:debug) { |m| query_log << m }
          logger.define_singleton_method(:warn)  { |_m| nil }
          logger.define_singleton_method(:error) { |_m| nil }

          original_loggers = db.loggers.dup
          db.loggers << logger

          actor.action

          db.loggers.replace(original_loggers)

          signal_queries = query_log.count { |q| q.to_s.include?('synapse_signals') }
          expect(signal_queries).to be <= 1
        end
      end

      context 'with multiple active synapses' do
        let!(:synapse_a) do
          Legion::Extensions::Synapse::Data::Model::Synapse.create(
            status: 'active', baseline_throughput: 5.0
          )
        end
        let!(:synapse_b) do
          Legion::Extensions::Synapse::Data::Model::Synapse.create(
            status: 'active', baseline_throughput: 5.0
          )
        end

        it 'processes all active synapses in a single signals query' do
          query_log = []
          db = Sequel::Model.db
          logger = Object.new
          logger.define_singleton_method(:info)  { |m| query_log << m }
          logger.define_singleton_method(:debug) { |m| query_log << m }
          logger.define_singleton_method(:warn)  { |_m| nil }
          logger.define_singleton_method(:error) { |_m| nil }

          original_loggers = db.loggers.dup
          db.loggers << logger

          result = actor.action

          db.loggers.replace(original_loggers)

          expect(result[:updated]).to eq(2)
          signal_queries = query_log.count { |q| q.to_s.include?('synapse_signals') }
          expect(signal_queries).to be <= 1
        end
      end

      context 'with a new active synapse' do
        let!(:synapse) { Legion::Extensions::Synapse::Data::Model::Synapse.create(status: 'active') }

        it 'keeps a silent zero baseline without reporting an anomaly' do
          expect(Sequel::Model.db).not_to receive(:execute_dui)
          expect(actor.action).to eq(spikes: 0, droughts: 0, updated: 0)
          expect(synapse.reload.baseline_throughput).to eq(0.0)
        end

        it 'bootstraps from traffic without false spikes or unchanged writes in steady windows' do
          10.times do
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
              synapse_id: synapse.id, created_at: Time.now
            )
          end
          expect(actor.action).to eq(spikes: 0, droughts: 0, updated: 1)
          expect(synapse.reload.baseline_throughput).to eq(10.0)
          expect(Sequel::Model.db).not_to receive(:execute_dui)
          5.times do
            expect(actor.action).to eq(spikes: 0, droughts: 0, updated: 0)
          end
          expect(synapse.reload.baseline_throughput).to eq(10.0)
        end

        it 'can detect a drought after bootstrapping a sufficiently busy baseline' do
          100.times do
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(
              synapse_id: synapse.id, created_at: Time.now
            )
          end
          expect(actor.action).to eq(spikes: 0, droughts: 0, updated: 1)
          Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).update(created_at: Time.now - 120)
          expect(actor.action).to eq(spikes: 0, droughts: 1, updated: 1)
          expect(synapse.reload.baseline_throughput).to eq(90.0)
        end

        it 'updates the baseline without treating one high reading as sustained traffic' do
          10.times do
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id)
          end
          actor.action
          30.times do
            Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: synapse.id)
          end
          expect(actor.action).to eq(spikes: 0, droughts: 0, updated: 1)
          expect(synapse.reload.baseline_throughput).to eq(13.0)
        end
      end

      context 'with a measured throughput baseline' do
        let!(:link) { Legion::Extensions::Synapse::Data::Model::Synapse.create(status: 'active', baseline_throughput: 1.0) }
        let(:origin) { Time.now.floor }

        before { allow(Process).to receive(:clock_gettime).and_call_original }

        def sample(at:, count: 0, metric: :spikes, **)
          now = origin + at
          allow(Time).to receive(:now).and_return(now)
          allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC, :float_millisecond).and_return(at * 1000.0)
          count.times { Legion::Extensions::Synapse::Data::Model::SynapseSignal.create(synapse_id: link.id, created_at: now) }
          actor.action.fetch(metric)
        end

        it 'requires elapsed time across elevated samples even when windows overlap' do
          expect(sample(at: 0, count: 10)).to eq(0)
          expect(sample(at: 30, count: 10)).to eq(0)
          expect(sample(at: 60, count: 10)).to eq(1)
        end

        it 'drops a brief burst when the rolling window returns to normal' do
          expect(sample(at: 0, count: 10)).to eq(0)
          expect(sample(at: 30)).to eq(0)
          expect(sample(at: 60)).to eq(0)
          expect(sample(at: 90, count: 20)).to eq(0)
        end

        it 'loses continuity after a missed interval or a route revision' do
          expect(sample(at: 0, count: 10)).to eq(0)
          expect(sample(at: 60, count: 10)).to eq(0)
          expect(sample(at: 90, count: 10)).to eq(0)
          link.update(version: link.version + 1)
          expect(sample(at: 120, count: 10)).to eq(0)
        end

        it 'tracks a duration longer than a single counting window' do
          Legion::Settings.with_overlay(extensions: { synapse: { homeostasis: { spike_duration_seconds: 90, baseline_alpha: 0 } } }) do
            expect([0, 30, 60, 90].map { |at| sample(at: at, count: 8) }).to eq([0, 0, 0, 1])
          end
        end

        it 'clears elevated samples when Data becomes unavailable' do
          expect(sample(at: 0, count: 10)).to eq(0)
          expect(sample(at: 30, count: 10)).to eq(0)
          Legion::Settings.with_overlay(data: { connected: false }) do
            expect(actor.action).to eq(status: :skipped, reason: :no_data)
          end
          expect(sample(at: 60, count: 10)).to eq(0)
        end

        it 'uses the first empty window and elapsed silence without counting overlapping seconds twice' do
          expect(0.step(510, 30).map { |at| sample(at: at, metric: :droughts) }).to all(eq(0))
          expect(sample(at: 540, metric: :droughts)).to eq(1)
          expect(link.refresh.baseline_throughput).to be_within(0.000001).of(0.9**19)
        end

        it 'restarts the silence measurement on new traffic' do
          Legion::Settings.with_overlay(extensions: { synapse: { homeostasis: { drought_multiplier: 2, baseline_alpha: 0 } } }) do
            readings = [0, 30, 60, 90, 120, 150, 180].map do |at|
              sample(at: at, count: at == 60 ? 1 : 0, metric: :droughts)
            end
            expect(readings).to eq([0, 0, 0, 0, 0, 0, 1])
          end
        end

        it 'cannot infer silence in the gaps between disjoint sampling windows' do
          policy = { window_seconds: 30, interval_seconds: 45, drought_multiplier: 1, baseline_alpha: 0 }
          Legion::Settings.with_overlay(extensions: { synapse: { homeostasis: policy } }) do
            expect([0, 45, 90].map { |at| sample(at: at, metric: :droughts) }).to eq([0, 0, 0])
          end
        end
      end

      context 'with an inactive synapse' do
        let!(:inactive) do
          Legion::Extensions::Synapse::Data::Model::Synapse.create(
            status: 'inactive', baseline_throughput: 10.0
          )
        end

        it 'skips inactive synapses' do
          result = actor.action
          expect(result).to include(updated: 0)
        end
      end
    end
  end

  describe Legion::Extensions::Synapse::Actor::Decay do
    let(:actor) { described_class.allocate }

    it('returns self.class as runner_class') { expect(actor.runner_class).to eq(described_class) }
    it('runs every 3600 seconds') { expect(actor.time).to eq(3600) }
    it('responds to action') { expect(actor).to respond_to(:action) }
  end

  describe Legion::Extensions::Synapse::Actor::Propose do
    let(:actor) { described_class.allocate }

    it 'honors the configured proposal interval before the host creates the timer' do
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { proactive_interval: 47 } } }) do
        expect(actor.time).to eq(47)
      end
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { proactive_interval: 0 } } }) do
        expect { actor.time }.to raise_error(ArgumentError, /proactive_interval/)
      end
    end

    it('has runner_function propose_proactive') { expect(actor.runner_function).to eq('propose_proactive') }
    it('runs every 300 seconds') { expect(actor.time).to eq(300) }
    it('does not use runner') { expect(actor.use_runner?).to be false }
    it('does not check subtask') { expect(actor.check_subtask?).to be false }
    it('does not generate task') { expect(actor.generate_task?).to be false }
  end

  describe Legion::Extensions::Synapse::Actor::Challenge do
    let(:actor) { described_class.allocate }

    it('has runner_function run_challenge_cycle') { expect(actor.runner_function).to eq('run_challenge_cycle') }
    it('runs every 60 seconds') { expect(actor.time).to eq(60) }
    it('does not use runner') { expect(actor.use_runner?).to be false }
  end

  describe Legion::Extensions::Synapse::Actor::BlastRadius do
    let(:actor) { described_class.allocate }

    it('has runner_function compute') { expect(actor.runner_function).to eq('compute') }
    it('runs every 1800 seconds') { expect(actor.time).to eq(1800) }
    it('does not use runner') { expect(actor.use_runner?).to be false }
    it('does not check subtask') { expect(actor.check_subtask?).to be false }
    it('does not generate task') { expect(actor.generate_task?).to be false }
    it('returns self.class as runner_class') { expect(actor.runner_class).to eq(described_class) }
  end
end
