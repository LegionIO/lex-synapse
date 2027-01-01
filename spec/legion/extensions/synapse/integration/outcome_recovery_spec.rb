# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/integration'

RSpec.describe Legion::Extensions::Synapse::Integration, 'distributed task outcome recovery' do
  let(:client) { Legion::Extensions::Synapse::Client.new }
  let(:synapse) { client.create(source_function_id: 3, target_function_id: 4, relationship_id: 2) }

  before do
    DB.create_table(:tasks) do
      primary_key :id
      Integer :relationship_id
      Integer :function_id
      String :status
    end
    DB.create_table(:functions) do
      primary_key :id
      String :name
      Integer :runner_id
    end
    DB.create_table(:runners) do
      primary_key :id
      String :namespace
    end
    stub_const('Legion::Data::Model::Task', Class.new(Sequel::Model) { set_dataset :tasks })
    stub_const('Legion::Data::Model::Function', Class.new(Sequel::Model) { set_dataset :functions })
    stub_const('Legion::Data::Model::Runner', Class.new(Sequel::Model) { set_dataset :runners })
    allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[task function runner])
    Legion::Data::Model::Runner.insert(id: 5, namespace: 'Example::Worker')
    Legion::Data::Model::Function.insert(id: 4, runner_id: 5, name: 'perform')
    Legion::Data::Model::Function.insert(id: 6, runner_id: 5, name: 'other')
  end

  after do
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).delete
    synapse.delete
    DB.drop_table(:tasks, :functions, :runners)
  end

  def pending_task(status:, relationship_id: 2, function_id: 4, runner: 'Example::Worker', method: 'perform', **)
    task = Legion::Data::Model::Task.create(relationship_id: relationship_id, function_id: function_id, status: status)
    result = described_class.evaluate_relationship(relationship_id: synapse.relationship_id, payload: {}, evaluation_key: "task:#{task.id}")
    described_class.attach_task(signal_id: result.fetch(:signal_id), task_id: task.id, runner_class: runner, function: method)
    Legion::Extensions::Synapse::Data::Model::SynapseSignal[result.fetch(:signal_id)]
  end

  it 'reconciles only matched final tasks and shares the claim with late host events' do
    completed = pending_task(status: 'task.completed')
    failed = pending_task(status: 'task.exception')
    unconfirmed = [
      pending_task(status: 'task.failed', function_id: 6), pending_task(status: 'task.completed', relationship_id: 77),
      pending_task(status: 'task.completed', runner: 'Another::Worker'), pending_task(status: 'task.completed', method: 'other'),
      pending_task(status: 'task.delayed'), pending_task(status: 'task.retry_pending'), pending_task(status: 'transformer.failed')
    ]
    expect(described_class.recover_outcomes(limit: 1)).to eq(recorded: 1)
    expect(completed.refresh.downstream_outcome).to eq('success')
    expect(failed.refresh.downstream_outcome).to be_nil
    expect(synapse.refresh.confidence).to be_within(1e-8).of(0.72)
    expect(described_class.recover_outcomes(limit: 10)).to eq(recorded: 1)
    expect(failed.refresh.downstream_outcome).to eq('failed')
    expect(described_class.recover_outcomes(limit: 10)).to eq(recorded: 0)
    expect(described_class.record_outcome(task_id: completed.task_id, runner_class: 'Example::Worker', function: 'perform',
                                          outcome: :success)).to eq(recorded: 0)
    expect(synapse.refresh.confidence).to be_within(1e-8).of(0.67)
    expect(unconfirmed.map { |signal| signal.refresh.downstream_outcome }).to all(be_nil)
  end

  it 'closes neutral tasks once and leaves the recovery budget available for real results' do
    neutral = %w[skipped cancelled expired blocked].map { |name| pending_task(status: "task.#{name}") }
    expect(described_class.recover_outcomes(limit: 4)).to eq(recorded: 4)
    expect(neutral.map { |signal| signal.refresh.downstream_outcome }).to eq(%w[skipped cancelled expired blocked])
    expect(described_class.recover_outcomes(limit: 4)).to eq(recorded: 0)
    expect(synapse.refresh.confidence).to eq(0.7)
    expect(client.report(synapse_id: synapse.id)).to include(
      completed_outcomes_24h: 0, neutral_outcomes_24h: 4, unresolved_signals_24h: 0, success_rate: nil
    )
    expect(client.gaia_reflection[:workflow_outcomes_1h]).to include(
      include(synapse_id: synapse.id, outcomes: { skipped: 1, cancelled: 1, expired: 1, blocked: 1 })
    )

    confirmed = pending_task(status: 'task.completed')
    expect(described_class.recover_outcomes(limit: 1)).to eq(recorded: 1)
    expect(confirmed.refresh.downstream_outcome).to eq('success')
    Legion::Data::Model::Task[neutral.first.task_id].update(status: 'task.completed')
    Legion::Data::Model::Task[neutral.last.task_id].update(status: 'task.failed')
    expect(described_class.recover_outcomes(limit: 2)).to eq(recorded: 2)
    expect(described_class.recover_outcomes(limit: 2)).to eq(recorded: 0)
    expect(synapse.refresh.confidence).to be_within(1e-8).of(0.69)
    expect(client.report(synapse_id: synapse.id)).to include(
      completed_outcomes_24h: 3, neutral_outcomes_24h: 2, unresolved_signals_24h: 0, success_rate: 0.6667
    )
  end

  it 'runs only in live maintenance and honors the independent recovery budget' do
    signal = pending_task(status: 'task.completed')
    limits = { traffic_sample_limit: 0, outcome_recovery_limit: 0 }
    Legion::Settings.with_overlay(extensions: { synapse: { crystallize: limits } }) do
      client.crystallize
      expect(signal.refresh.downstream_outcome).to be_nil
      limits[:outcome_recovery_limit] = 1
      client.crystallize(signal_pairs: [])
      expect(signal.refresh.downstream_outcome).to be_nil
      client.crystallize
      expect(signal.refresh.downstream_outcome).to eq('success')
    end
  end
end
