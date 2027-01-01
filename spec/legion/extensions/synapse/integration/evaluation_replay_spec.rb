# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/integration'

RSpec.describe Legion::Extensions::Synapse::Integration, 'Tasker result replay' do
  let(:client) { Legion::Extensions::Synapse::Client.new }
  let(:synapse) { client.create(source_function_id: 31, target_function_id: 32, relationship_id: 6) }
  let(:signals) { Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id) }
  let(:key) { 'task:14:relationship:6:child:0' }
  let(:destination) { { task_id: 456, runner_class: 'Example::Target', function: 'consume' } }

  after do
    signals.delete
    synapse.delete
  end

  def evaluate(key:, value:, **)
    described_class.evaluate_relationship(relationship_id: synapse.relationship_id, payload: { value: value }, evaluation_key: key)
  end

  it 'does not evaluate or reuse a tracked decision when Tasker reports a different parent tenant' do
    fields = { payload: { value: 1 }, evaluation_key: key, scope_mismatch: true }
    expect(described_class.evaluate_relationship(relationship_id: 14, **fields)).to eq(wrapped: false)
    mismatch = { wrapped: true, allowed: false, reason: :scope_mismatch }
    expect(described_class.evaluate_relationship(relationship_id: synapse.relationship_id, **fields)).to eq(mismatch)
    expect(signals.count).to be_zero
    expect(evaluate(key: key, value: 1)).to include(allowed: true)
    expect(described_class.evaluate_relationship(relationship_id: synapse.relationship_id, **fields)).to eq(mismatch)
    expect(signals.count).to eq(1)
    expect(synapse.refresh.confidence).to eq(0.7)
  end

  it 'awards credit on the actual destination outcome and omits untransformed input from the signal' do
    decision = evaluate(key: key, value: 'source payload')
    expect(evaluate(key: key, value: 'source payload')).to eq(decision)
    expect(signals.count).to eq(1)
    expect(signals.first.evaluation_result).not_to include('source payload')
    expect(synapse.refresh.confidence).to eq(0.7)
    described_class.attach_task(signal_id: decision.fetch(:signal_id), **destination)
    2.times { described_class.record_outcome(outcome: :success, **destination) }
    expect(synapse.refresh.confidence).to be_within(1e-8).of(0.72)
    expect(synapse.consecutive_successes).to eq(1)
  end

  it 'applies one penalty without a speculative reward for a failed task' do
    decision = evaluate(key: key, value: 9)
    described_class.attach_task(signal_id: decision.fetch(:signal_id), **destination)
    2.times { described_class.record_outcome(outcome: :failed, **destination) }
    expect(synapse.refresh.confidence).to be_within(1e-8).of(0.65)
    expect(signals.first).to have_attributes(success_credit_pending: false, downstream_outcome: 'failed')
  end

  %w[skipped cancelled expired blocked].each do |reason|
    it "settles a #{reason} task without learning from it, including older host failure events" do
      decision = evaluate(key: key, value: 1)
      described_class.attach_task(signal_id: decision.fetch(:signal_id), **destination)
      status = "task.#{reason}"
      2.times { Legion::Events.emit('task.failed', **destination, status: status) }
      expect(signals.first.downstream_outcome).to eq(reason)
      expect(synapse.refresh.confidence).to eq(0.7)
      expect(synapse.consecutive_successes).to eq(0)
      2.times { Legion::Events.emit('task.completed', **destination, status: 'task.completed') }
      Legion::Events.emit('task.failed', **destination, status: status)
      expect(signals.first.downstream_outcome).to eq('success')
      expect(synapse.refresh.confidence).to be_within(1e-8).of(0.72)
      expect(synapse.consecutive_successes).to eq(1)
    end
  end

  %w[skipped cancelled].each do |reason|
    it "records the dedicated task.#{reason} event without resetting a success streak" do
      synapse.update(consecutive_successes: 7)
      decision = evaluate(key: key, value: 1)
      described_class.attach_task(signal_id: decision.fetch(:signal_id), **destination)
      status = "task.#{reason}"
      2.times { Legion::Events.emit(status, **destination, status: status) }
      expect(signals.first.downstream_outcome).to eq(reason)
      expect(synapse.refresh).to have_attributes(confidence: 0.7, consecutive_successes: 7)
      2.times { Legion::Events.emit('task.failed', **destination, status: 'task.exception') }
      expect(signals.first.downstream_outcome).to eq('failed')
      expect(synapse.refresh.confidence).to be_within(1e-8).of(0.65)
    end
  end

  it 'does not grade a retry, an unknown status, a contradictory receipt or an intermediate runner' do
    decision = evaluate(key: key, value: 1)
    described_class.attach_task(signal_id: decision.fetch(:signal_id), **destination)
    %w[task.retry_pending task.queued task.unrecognized task.completed].each do |status|
      Legion::Events.emit('task.failed', **destination, status: status)
    end
    Legion::Events.emit('task.skipped', **destination, function: 'condition', status: 'task.skipped')
    Legion::Events.emit('task.completed', **destination, status: 'task.failed')
    expect(signals.first.downstream_outcome).to be_nil
    expect(synapse.refresh.confidence).to eq(0.7)
    expect(client.report(synapse_id: synapse.id)).to include(unresolved_signals_24h: 1, neutral_outcomes_24h: 0)
  end

  it 'keeps each denied result position separate and replays the original rejection after a rule edit' do
    synapse.update(attention: Legion::JSON.dump({ all: [{ fact: 'results.value', operator: 'equal', value: 'keep' }] }))
    denied = evaluate(key: key, value: 'drop')
    expect(denied).to include(wrapped: true, allowed: false)
    synapse.update(attention: nil)
    expect(evaluate(key: key, value: 'drop')).to eq(denied)
    expect(evaluate(key: 'task:14:relationship:6:child:1', value: 'drop')).to include(allowed: true)
    expect(signals.count).to eq(2)
    expect(synapse.refresh.confidence).to eq(0.7)
  end

  it 'cannot reuse an accepted pass-through decision for a different result' do
    synapse.update(attention: Legion::JSON.dump({ all: [{ fact: 'results.value', operator: 'equal', value: 'keep' }] }))
    expect(evaluate(key: key, value: 'keep')).to include(allowed: true)
    expect { evaluate(key: key, value: 'drop') }.to raise_error(ArgumentError, /different result/)
    expect(signals.count).to eq(1)
    expect(synapse.refresh.confidence).to eq(0.7)
  end

  it 'accepts reordered object fields on replay and preserves the order of arrays' do
    first = evaluate(key: key, value: [{ b: 2, a: 1 }, 42])
    expect(evaluate(key: key, value: [{ a: 1, b: 2 }, 42])).to eq(first)
    expect { evaluate(key: key, value: [42, { a: 1, b: 2 }]) }.to raise_error(ArgumentError, /different result/)
    expect(signals.count).to eq(1)
  end

  it 'returns the winning mapped result without repeating the transform' do
    synapse.update(transform: Legion::JSON.dump({ engine: 'jsonpath', template: '$.results.value' }))
    decision = evaluate(key: key, value: { result: 7 })
    expect(decision).to include(transformed: true, result: { result: 7 })
    synapse.update(transform: 'must not be evaluated a second time')
    expect(evaluate(key: key, value: { result: 8 })).to eq(decision)
    expect(signals.count).to eq(1)
  end

  it 'does not bypass an intervening route suspension' do
    expect(evaluate(key: key, value: 7)).to include(allowed: true)
    synapse.update(status: 'dampened')
    expect(evaluate(key: key, value: 7)).to include(allowed: false, error: 'synapse not active')
  end

  it 'leaves parentless polls independent' do
    2.times { evaluate(key: nil, value: 7) }
    expect(signals.count).to eq(2)
    expect(signals.select_map(:evaluation_result)).to eq([nil, nil])
  end

  it 'records one signal when transforms finish concurrently without holding a transaction across either transform' do
    synapse.update(transform: '{"template":"template"}')
    ready = Queue.new
    release = Queue.new
    transformer = double('transformer')
    allow(Legion::Extensions::Transformer::Client).to receive(:new).and_return(transformer)
    allow(transformer).to receive(:transform) do
      raise 'database held across transform' if synapse.db.in_transaction?

      ready << true
      value = release.pop(timeout: 5)
      raise 'transform stalled' unless value

      { success: true, result: { result: value } }
    end
    request_key = key
    workers = Array.new(2) { Thread.new { evaluate(key: request_key, value: 8) } }
    2.times { expect(ready.pop(timeout: 5)).to be(true) }
    2.times { |index| release << index }
    outcomes = workers.map(&:value)
    expect(outcomes.uniq.size).to eq(1)
    expect(signals.count).to eq(1)
  ensure
    workers&.size&.times { release << 0 }
    workers&.each(&:join)
  end
end
