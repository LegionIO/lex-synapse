# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/integration'
require 'legion/extensions/synapse/helpers/relationship_wrapper'

RSpec.describe Legion::Extensions::Synapse::Integration do
  let(:client) { Legion::Extensions::Synapse::Client.new }
  let(:synapse) { client.create(source_function_id: 1, target_function_id: 2, relationship_id: 123) }

  after do
    Legion::Extensions::Synapse::Data::Model::SynapseChallenge.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseProposal.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseMutation.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::Synapse.each(&:delete)
  end

  it 'leaves unwrapped relationships to tasker' do
    expect(described_class.evaluate_relationship(relationship_id: 999, payload: {})).to eq(wrapped: false)
  end

  context 'when the host changes the active extension set' do
    let(:target) { { task_id: 456, runner_class: 'Example::Target', function: 'consume' } }
    let(:signal) do
      synapse
      result = described_class.evaluate_relationship(relationship_id: 123, payload: {}, evaluation_key: 'original')
      described_class.attach_task(signal_id: result.fetch(:signal_id), **target)
      Legion::Extensions::Synapse::Data::Model::SynapseSignal[result[:signal_id]]
    end

    before do
      allow(Legion::Extensions).to receive(:dispatch_allowed_for_runner?).with(Legion::Extensions::Synapse::Runners::Evaluate).and_return(true)
      allow(described_class).to receive(:data_connection).and_return(DB)
      signal
    end

    def assert_dormant
      expect(described_class.evaluate_relationship(relationship_id: 123, payload: {})).to eq(wrapped: false)
      expect(described_class.evaluate_relationship(relationship_id: 123, payload: {}, evaluation_key: 'inactive')).to eq(wrapped: false, allowed: false)
      expect(described_class.evaluate_relationship(relationship_id: 123, payload: {}, review_task: {})).to eq(wrapped: false, allowed: false)
      expect(described_class.record_outcome(**target, outcome: :success)).to eq(recorded: 0)
      expect(described_class.recover_outcomes(limit: 5)).to eq(recorded: 0)
      expect { described_class.attach_task(signal_id: signal.id, **target) }.to raise_error(Sequel::Error, /inactive/)
      expect(signal.refresh.downstream_outcome).to be_nil
      expect(synapse.refresh.confidence).to eq(0.7)
      expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.count).to eq(1)
    end

    it 'ignores an unrelated completion after a role change without consulting the old store' do
      allow(Legion::Extensions).to receive(:dispatch_allowed_for_runner?).and_return(false)
      expect(described_class).not_to receive(:data_connection)
      Legion::Events.emit('task.completed', **target)
      assert_dormant
    end

    it 'honors a disabled extension even while the host still has a dispatchable handle' do
      Legion::Settings.with_overlay(extensions: { synapse: { enabled: false } }) { assert_dormant }
      expect(described_class.record_outcome(**target, outcome: :success)).to eq(recorded: 1)
      expect(described_class.record_outcome(**target, outcome: :success)).to eq(recorded: 0)
      expect(synapse.refresh.confidence).to eq(0.72)
    end

    it 'does not bypass an enrolled route or touch stale signals during a database rebind' do
      other = Sequel.sqlite
      allow(described_class).to receive(:data_connection).and_return(other)
      expect { described_class.evaluate_relationship(relationship_id: 123, payload: {}) }.to raise_error(Sequel::Error, /connection/)
      expect { described_class.record_outcome(**target, outcome: :success) }.to raise_error(Sequel::Error, /connection/)
      expect { described_class.recover_outcomes(limit: 5) }.to raise_error(Sequel::Error, /connection/)
      expect { described_class.attach_task(signal_id: signal.id, **target) }.to raise_error(Sequel::Error, /connection/)
      expect(signal.refresh.downstream_outcome).to be_nil
      expect(synapse.refresh.confidence).to eq(0.7)
    ensure
      other&.disconnect
    end
  end

  it 'never evaluates an unrelated observing route when the relationship ID is missing' do
    client.create(source_function_id: 1, target_function_id: 2, origin: 'emergent')
    expect(described_class.evaluate_relationship(relationship_id: nil, payload: {})).to eq(wrapped: false)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.count).to be_zero
  end

  it 'retains a legacy caller’s prepared results and arguments when the new metadata is omitted' do
    rule = { all: [{ fact: 'results.label', operator: 'equal', value: 'ready' }] }
    synapse.update(attention: Legion::JSON.dump(rule), transform: Legion::JSON.dump({ engine: 'jsonpath', template: '$.args' }))
    payload = { results: { label: 'ready' }, args: { value: 7 } }
    expect(described_class.evaluate_relationship(relationship_id: 123, payload: payload)).to include(allowed: true, result: { value: 7 })
    expect(described_class.evaluate_relationship(relationship_id: 123, payload: payload, original_args: {})).to include(allowed: false)
  end

  it 'evaluates real Tasker results and original arguments through the conditioner and transformer' do
    conditions = { all: [{ fact: 'results.label', operator: 'equal', value: 'warehouse' },
                         { fact: 'function_args.scheduled', operator: 'equal', value: true }] }
    Legion::Extensions::Synapse::Helpers::RelationshipWrapper.wrap(
      relationship: { id: 12, trigger_id: 13, action_id: 14, conditions: Legion::JSON.dump(conditions),
                      transformation: '$.results.record', engine: 'jsonpath' }
    )
    payload = { label: 'warehouse', record: { id: 9 } }.freeze
    result = described_class.evaluate_relationship(relationship_id: 12, payload: payload, original_args: { scheduled: true })
    expect(result).to include(wrapped: true, allowed: true, transformed: true, result: { id: 9 })
    denied = described_class.evaluate_relationship(relationship_id: 12, payload: payload, original_args: { scheduled: false })
    expect(denied).to include(wrapped: true, allowed: false, transformed: false)
  end

  it 'evaluates a wrapped relationship and correlates its signal with a child task' do
    synapse
    evaluation = described_class.evaluate_relationship(relationship_id: 123, payload: { value: 42 })
    expect(evaluation).to include(wrapped: true, allowed: true, result: { value: 42 })
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.task_id).to eq(456)
  end

  it 'makes task attachment idempotent and rejects reassignment before publication' do
    evaluation = client.evaluate(synapse_id: synapse.id)
    2.times do
      expect(described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456,
                                         runner_class: 'Example::Target', function: 'consume')).to include(success: true)
    end
    expect do
      described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 789, runner_class: 'Example::Other', function: 'consume')
    end.to raise_error(Sequel::Error, /already correlated/)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.task_id).to eq(456)
  end

  it 'raises for missing evaluation signals rather than permitting uncorrelated publication' do
    expect do
      described_class.attach_task(signal_id: 999_999, task_id: 456, runner_class: 'Example::Target', function: 'consume')
    end.to raise_error(Sequel::Error, /signal is missing/)
  end

  it 'blocks dampened wrapped relationships' do
    synapse.update(status: 'dampened')
    expect(described_class.evaluate_relationship(relationship_id: 123, payload: {})).to include(wrapped: true, allowed: false)
  end

  it 'records host failure events once and resets the success streak' do
    evaluation = client.evaluate(synapse_id: synapse.id)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    listeners = {}
    events = double('HostEvents')
    allow(events).to receive(:on) { |name, &handler| listeners[name] = handler }
    described_class.install_events!(events: events)
    described_class.install_events!(events: events)
    expect(events).to have_received(:on).with('task.failed').once
    expect(events).to have_received(:on).with('task.completed').once
    before = synapse.refresh.confidence
    2.times { listeners.fetch('task.failed').call(task_id: 456, runner_class: 'Example::Target', function: 'consume') }
    expect(synapse.refresh.confidence).to be_within(0.0001).of(before - 0.05)
    expect(synapse.consecutive_successes).to eq(0)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count).to eq(1)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.downstream_outcome).to eq('failed')
  end

  it 'records successful completion without counting a duplicate outcome' do
    evaluation = client.evaluate(synapse_id: synapse.id)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    expect(described_class.record_outcome(task_id: 456, outcome: :success, runner_class: 'Example::Target', function: 'consume')).to eq(recorded: 1)
    expect(described_class.record_outcome(task_id: 456, outcome: :failed, runner_class: 'Example::Target', function: 'consume')).to eq(recorded: 0)
    expect(client.report(synapse_id: synapse.id)[:success_rate]).to eq(1.0)
  end

  it 'reports correlated outcomes once while leaving undispatched evaluations unresolved' do
    client.evaluate(synapse_id: synapse.id)
    %i[success failed].each_with_index do |outcome, task_id|
      evaluation = client.evaluate(synapse_id: synapse.id)
      described_class.attach_task(signal_id: evaluation[:signal_id], task_id: task_id, runner_class: 'Example::Target', function: 'consume')
      2.times do
        described_class.record_outcome(task_id: task_id, outcome: outcome, runner_class: 'Example::Target', function: 'consume')
      end
    end
    expect(client.report(synapse_id: synapse.id)).to include(
      signals_24h: 3, completed_outcomes_24h: 2, successful_outcomes_24h: 1,
      failed_outcomes_24h: 1, unresolved_signals_24h: 1, evaluation_successes_24h: 3, success_rate: 0.5
    )
  end

  it 'ignores intermediate stage completion sharing the target task ID' do
    evaluation = client.evaluate(synapse_id: synapse.id)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    result = described_class.record_outcome(task_id: 456, outcome: :success, runner_class: 'Example::Transformer', function: 'transform')
    expect(result).to eq(recorded: 0)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.downstream_outcome).to be_nil
  end

  it 'ignores unrelated host tasks' do
    expect(described_class.record_outcome(task_id: nil, outcome: :failed, runner_class: 'Example::Target', function: 'consume')).to eq(recorded: 0)
    expect(described_class.record_outcome(task_id: 999, outcome: :failed, runner_class: 'Example::Target', function: 'consume')).to eq(recorded: 0)
  end

  it 'recovers observe confidence from confirmed successes exactly once per signal' do
    synapse.update(confidence: 0.25)
    3.times do |task_id|
      evaluation = client.evaluate(synapse_id: synapse.id)
      expect(evaluation[:mode]).to eq(:observe)
      described_class.attach_task(signal_id: evaluation[:signal_id], task_id: task_id, runner_class: 'Example::Target', function: 'consume')
      2.times do
        described_class.record_outcome(task_id: task_id, outcome: :success, runner_class: 'Example::Target', function: 'consume')
      end
    end

    expect(synapse.refresh.confidence).to be_within(0.0001).of(0.31)
    expect(synapse.consecutive_successes).to eq(3)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).where(success_credit_pending: true).count).to eq(0)
    expect(client.evaluate(synapse_id: synapse.id)[:mode]).to eq(:filter)
  end

  it 'does not award an evaluation success twice after confidence falls into observe mode' do
    evaluation = client.evaluate(synapse_id: synapse.id)
    expect(synapse.refresh.confidence).to be_within(0.0001).of(0.72)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    synapse.update(confidence: 0.2)

    described_class.record_outcome(task_id: 456, outcome: :success, runner_class: 'Example::Target', function: 'consume')

    expect(synapse.refresh.confidence).to eq(0.2)
    expect(synapse.consecutive_successes).to eq(1)
  end

  it 'preserves the original unkeyed confidence eligibility across a neutral result and later completion' do
    [0.25, 0.7].each_with_index do |score, task_id|
      synapse.update(confidence: score, consecutive_successes: 0)
      evaluation = client.evaluate(synapse_id: synapse.id)
      target = { task_id: task_id, runner_class: 'Example::Target', function: 'consume' }
      described_class.attach_task(signal_id: evaluation.fetch(:signal_id), **target)
      before = synapse.refresh.confidence
      Legion::Events.emit('task.skipped', **target)
      expect(synapse.refresh.confidence).to eq(before)
      2.times { Legion::Events.emit('task.completed', **target) }
      expect(synapse.refresh.confidence).to be_within(1e-8).of(score + 0.02)
      expect(synapse.consecutive_successes).to eq(1)
    end
  end

  it 'credits observed work using current confidence and streak when its result arrives' do
    synapse.update(confidence: 0.25)
    evaluation = client.evaluate(synapse_id: synapse.id)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    synapse.update(confidence: 0.7, consecutive_successes: 50)

    described_class.record_outcome(task_id: 456, outcome: :success, runner_class: 'Example::Target', function: 'consume')

    expect(synapse.refresh.confidence).to be_within(0.0001).of(0.77)
    expect(synapse.consecutive_successes).to eq(51)
  end

  it 'rolls back the success claim if applying its credit fails' do
    synapse.update(confidence: 0.25)
    evaluation = client.evaluate(synapse_id: synapse.id)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    allow(Legion::Extensions::Synapse::Helpers::Confidence).to receive(:adjust_persisted).and_raise(Sequel::DatabaseError, 'write failed')

    expect do
      described_class.record_outcome(task_id: 456, outcome: :success, runner_class: 'Example::Target', function: 'consume')
    end.to raise_error(Sequel::DatabaseError, 'write failed')

    signal = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first
    expect(signal.downstream_outcome).to be_nil
    expect(signal.success_credit_pending).to be true
    expect(synapse.refresh.confidence).to eq(0.25)
  end

  it 'calls pain outside an enclosing outcome transaction' do
    evaluation = client.evaluate(synapse_id: synapse.id)
    described_class.attach_task(signal_id: evaluation[:signal_id], task_id: 456, runner_class: 'Example::Target', function: 'consume')
    allow(Legion::Extensions::Synapse::Client).to receive(:new).and_return(client)
    allow(client).to receive(:handle_pain).and_wrap_original do |handle_pain, **arguments|
      expect(synapse.db.in_transaction?).to be false
      handle_pain.call(**arguments)
    end

    expect(described_class.record_outcome(task_id: 456, outcome: :failed, runner_class: 'Example::Target', function: 'consume')).to eq(recorded: 1)
    expect(Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).first.downstream_outcome).to eq('failed')
  end
end
