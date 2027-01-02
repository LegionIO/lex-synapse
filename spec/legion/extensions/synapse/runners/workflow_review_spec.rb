# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/integration'
require 'legion/extensions/synapse/workflow/gaia_review'
require 'legion/data/connection'
require 'digest'
require 'tmpdir'

RSpec.describe Legion::Extensions::Synapse::Runners::GaiaReport, 'workflow review' do
  subject(:client) { Legion::Extensions::Synapse::Client.new }

  let(:tenant) { 'example' }
  let(:source) { 'Legion::Extensions::Agentic::Executive::Runners::Goals' }
  let(:destination) { 'Example::Runners::Projects' }
  let(:signals) { Legion::Extensions::Synapse::Data::Model::SynapseSignal }
  let(:proposals) { Legion::Extensions::Synapse::Data::Model::SynapseProposal }
  let(:verdicts) { Legion::Extensions::Synapse::Data::Model::SynapseChallenge }
  let(:tasks) { Legion::Data::Model::Task }
  let(:review) { delivery(route: review_route, status: 'task.queued') }

  let(:review_route) do
    trigger = register(extension: 'agentic_executive', runner: source, function: 'advance', remote_invocable: false)
    action = register(extension: 'synapse', runner: described_class.name, function: 'review_workflow')
    conditions = Legion::JSON.dump({ all: [{ fact: 'results.status', operator: 'equal', value: 'ready' }] })
    enroll(trigger: trigger, action: action, name: 'gaia.workflow.review', relationship_type: 'synapse_review', conditions: conditions)
  end

  let(:workflow) do
    trigger = register(extension: 'example', runner: 'Example::Runners::Collect', function: 'collect')
    action = register(extension: 'projects', runner: destination, function: 'submit')
    enroll(trigger: trigger, action: action, name: 'submit projects')
  end

  around do |example|
    if example.metadata[:file_backed]
      with_file_backed_synapse_data { example.run }
    else
      Legion::Extensions::Synapse::Data::Model::Synapse.db.transaction(rollback: :always) { example.run }
    end
  end

  def with_file_backed_synapse_data
    models = %i[Synapse SynapseChallenge SynapseMutation SynapseProposal SynapseSignal].map do |name|
      Legion::Extensions::Synapse::Data::Model.const_get(name, false)
    end
    original = models.to_h { |model| [model, model.dataset] }
    original_default = Sequel::Model.db
    original_connection = Legion::Data::Connection.sequel
    Dir.mktmpdir('synapse-review-spec-') do |directory|
      database = Sequel.sqlite(File.join(directory, 'synapse.sqlite'), max_connections: 8, timeout: 5000)
      migrations = File.expand_path('../../../../../lib/legion/extensions/synapse/data/migrations', __dir__)
      Sequel::Migrator.run(database, migrations)
      Sequel::Model.db = database
      Legion::Data::Connection.sequel = database
      models.each { |model| model.set_dataset(database[original.fetch(model).first_source]) }
      yield
    ensure
      models.each { |model| model.set_dataset(original.fetch(model)) }
      Sequel::Model.db = original_default
      Legion::Data::Connection.sequel = original_connection
      database.disconnect
    end
  end

  before do
    catalog
    task_tables
    allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task])
  end

  def table(model:, name:, **, &definition)
    Legion::Extensions::Synapse::Data::Model::Synapse.db.create_table(name, &definition)
    stub_const("Legion::Data::Model::#{model}", Class.new(Sequel::Model) { set_dataset name })
  end

  def catalog
    table(model: 'Extension', name: :extensions) do
      primary_key :id
      String :name
      TrueClass :active, default: true
    end
    table(model: 'Runner', name: :runners) do
      primary_key :id
      Integer :extension_id
      String :namespace
      TrueClass :active, default: true
    end
    table(model: 'Function', name: :functions) do
      primary_key :id
      Integer :runner_id
      String :name
      TrueClass :active, default: true
      TrueClass :remote_invocable, default: true
    end
  end

  def task_tables
    table(model: 'Relationship', name: :relationships) do
      primary_key :id
      Integer :chain_id
      TrueClass :debug, default: false
      Integer :trigger_id
      Integer :action_id
      String :name
      String :status, default: 'active'
      String :relationship_type, default: 'chain'
      String :options
      String :conditions
      String :transformation
      String :engine
      TrueClass :allow_new_chains, default: true
      TrueClass :active, default: true
      Integer :delay, default: 0
    end
    table(model: 'Task', name: :tasks) do
      primary_key :id
      Integer :function_id
      Integer :parent_id
      Integer :master_id
      Integer :relationship_id
      String :status
      String :function_args
      String :results
      String :payload
      String :tenant_id
      DateTime :created, default: Sequel::CURRENT_TIMESTAMP
      DateTime :cancelled_at
    end
  end

  def register(extension:, runner:, function:, remote_invocable: true, **)
    entry = Legion::Data::Model::Extension.create(name: extension)
    target = Legion::Data::Model::Runner.create(extension_id: entry.id, namespace: runner)
    Legion::Data::Model::Function.create(runner_id: target.id, name: function, remote_invocable: remote_invocable)
  end

  def enroll(trigger:, action:, **attributes)
    edge = Legion::Data::Model::Relationship.create(trigger_id: trigger.id, action_id: action.id, **attributes)
    client.enroll_relationship(relationship_id: edge.id)
    Legion::Extensions::Synapse::Data::Model::Synapse.first(relationship_id: edge.id)
  end

  def delivery(route:, status:, tenant_id: tenant, parent: nil, **)
    target = Legion::Data::Model::Function[route.target_function_id]
    runner = Legion::Data::Model::Runner[target.runner_id]
    receipt = Legion::JSON.dump({ success: true, status: 'ready' }) if target.name == 'review_workflow'
    parent ||= tasks.create(function_id: route.source_function_id, status: 'task.completed', tenant_id: tenant_id, results: receipt)
    child = tasks.create(parent_id: parent.id, master_id: parent.id, function_id: target.id, relationship_id: route.relationship_id,
                         status: status, tenant_id: tenant_id, payload: 'unused task input')
    outcome = { 'task.failed' => 'failed', 'task.exception' => 'failed', 'task.completed' => 'success' }[status]
    signal = signals.create(synapse_id: route.id, task_id: child.id, target_runner_class: runner.namespace, target_function: target.name,
                            passed_attention: true, transform_success: true, downstream_outcome: outcome,
                            evaluation_key: "task:#{parent.id}:relationship:#{route.relationship_id}:child:0")
    { parent: parent, task: child, signal: signal }
  end

  def failure(tenant_id: tenant, **)
    delivery(route: workflow, status: 'task.failed', tenant_id: tenant_id)
  end

  def assess(job: review, **)
    task = job.fetch(:task)
    client.review_workflow(status: 'ready', task_id: task.id, parent_id: task.parent_id, master_id: task.master_id, **)
  end

  def commit_review(job:, result:, **)
    job[:task].update(status: 'task.completed', results: Legion::JSON.dump(result))
    job[:signal].update(downstream_outcome: 'success')
  end

  def history(tenant_id: tenant, **)
    Legion::Extensions::Synapse::Client.new.workflow_reviews(tenant_id: tenant_id, since: Time.now - 3600, limit: 10)
  end

  context 'when previewing an observation conversion' do
    let(:wrapper) { Legion::Extensions::Synapse::Helpers::RelationshipWrapper }
    let(:condition) { Legion::JSON.dump({ all: [{ fact: 'results.outcome', operator: 'equal', value: 'accepted' }] }) }
    let(:mapping) { '$.results.dispatch' }
    let(:edge) do
      relationship = Legion::Data::Model::Relationship[workflow.relationship_id]
      Legion::Data::Model::Runner.each { |runner| runner.update(name: runner.namespace.split('::').last.downcase) }
      relationship
    end

    before do
      table(model: 'Chain', name: :chains) do
        primary_key :id
        String :name
        TrueClass :active, default: true
      end
      DB.alter_table(:runners) { add_column :name, String }
      Legion::Data::Model::Relationship.set_dataset(:relationships)
      Legion::Data::Model::Runner.set_dataset(:runners)
      Legion::Data::Model::Chain.insert(id: 7, name: 'example.workflow')
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])
    end

    %i[attention transform].each do |learned|
      it "retains the existing edge and proven #{learned} while preview is unavailable" do
        if learned == :transform
          edge.update(conditions: condition)
          change = Legion::JSON.dump({ template: mapping, engine: 'jsonpath' })
        else
          edge.update(transformation: mapping, engine: 'jsonpath')
          change = condition
        end
        expect(client.mutate(synapse_id: workflow.id, mutation_type: "#{learned}_adjusted",
                             changes: { learned => change }, trigger: 'manual')).to include(success: true)
        before = [edge.values.dup, workflow.refresh.values.dup, workflow.mutations.map(&:values)]

        result = wrapper.conversion(relationship_id: edge.id, chain_id: 7, expected_revision: 'selected-revision')

        expect(result).to include(success: false, reason: :unavailable, relationship_id: edge.id, synapse_id: workflow.id, chain_id: 7)
        expect(result[:before]).to include(id: edge.id, chain_id: nil)
        expect(result[:after]).to include(id: edge.id, chain_id: 7, relationship_type: 'chain', allow_new_chains: false,
                                          conditions: condition, transformation: mapping, engine: 'jsonpath')
        expect(result[:provenance]).to include(learned => :mutation)
        expect(result[:loader_preview]).to include(success: false, error: :loader_unavailable)
        expect([edge.refresh.values, workflow.refresh.values, workflow.mutations.map(&:values)]).to eq(before)
      end
    end

    it 'holds duplicate wrappers without proposing another relationship identity' do
      route = workflow
      edge
      Legion::Extensions::Synapse::Data::Model::Synapse.create(route.values.except(:id))
      result = wrapper.conversion(relationship_id: edge.id, chain_id: 7, expected_revision: 'selected-revision')
      expect(result).to include(success: false, reason: :conflict, relationship_id: edge.id)
      expect(result[:conflicts]).to include(:synapse_id)
      expect(Legion::Data::Model::Relationship.count).to eq(1)
    end

    it 'keeps a three-field binding unverified without the distinct native stored revision' do
      edge.update(chain_id: 7, allow_new_chains: false)
      workflow.update(observation_binding: Legion::JSON.dump({ chain_id: 7, definition_digest: 'a' * 64, after_task_id: 0 }))
      before = workflow.values.dup

      expect(wrapper.status(relationship_id: edge.id)).to include(success: false, reason: :unverified_binding)
      expect(wrapper.effective_rules(synapse: workflow.values)).to be_nil
      expect(wrapper.enroll(relationship_id: edge.id)).to include(success: false, reason: :unverified_binding)
      expect(workflow.refresh.values).to eq(before)
      expect(signals.count).to eq(0)
    end

    it 'preserves an existing unkeyed attachment and normal legacy scoring without another observation' do
      job = delivery(route: workflow, status: 'task.completed')
      signal = job[:signal]
      signal.update(evaluation_key: nil, downstream_outcome: nil, success_credit_pending: true)
      before = [signal.values.dup, workflow.refresh.values.dup]
      integration = Legion::Extensions::Synapse::Integration

      expect(integration.observation(task_id: job[:task].id)).to be_nil
      expect(integration.record_observation!(task_id: job[:task].id, runner_class: destination, function: 'submit'))
        .to include(recorded: false, reason: :legacy_observation_exists, signal_id: signal.id)
      expect([signal.refresh.values, workflow.refresh.values]).to eq(before)
      expect(integration.attach_task(signal_id: nil, task_id: job[:task].id, runner_class: destination, function: 'submit')).to be_nil

      2.times do |index|
        expect(integration.record_outcome(task_id: job[:task].id, outcome: :success, status: 'task.completed',
                                          runner_class: destination, function: 'submit')).to eq(recorded: index.zero? ? 1 : 0)
      end
      expect(signal.refresh.values).to include(task_id: job[:task].id, evaluation_key: nil, downstream_outcome: 'success')
      expect(signals.count).to eq(1)
      expect(workflow.refresh.confidence).to be_within(0.00001).of(0.72)
      expect(integration.recover_outcomes(limit: 5)).to eq(recorded: 0)
    end

    it 'continues bounded recovery beyond an older unverifiable task and revisits unavailable evidence' do
      route = workflow
      route.update(observation_binding: Legion::JSON.dump({ chain_id: 7, definition_digest: 'a' * 64, after_task_id: 0 }))
      parent = tasks.create(function_id: route.source_function_id, status: 'task.completed', tenant_id: tenant)
      children = Array.new(2) do
        tasks.create(function_id: route.target_function_id, relationship_id: route.relationship_id, parent_id: parent.id,
                     master_id: parent.id, status: 'task.completed', tenant_id: tenant)
      end
      before = [route.refresh.values.dup, children.map { |child| child.values.dup }]
      inspected = []
      integration = Legion::Extensions::Synapse::Integration
      allow(integration).to receive(:record_outcome).and_wrap_original do |method, **arguments|
        inspected << arguments[:task_id]
        method.call(**arguments)
      end

      3.times { expect(integration.recover_outcomes(limit: 1)).to eq(recorded: 0) }

      expect(inspected.uniq).to match_array(children.map(&:id))
      expect(inspected.size).to eq(3)
      expect(signals.count).to eq(0)
      expect([route.refresh.values, children.map { |child| child.refresh.values }]).to eq(before)
    end
  end

  context 'with a persisted observer-bound child', file_backed: true do
    let(:integration) { Legion::Extensions::Synapse::Integration }
    let(:wrapper) { Legion::Extensions::Synapse::Helpers::RelationshipWrapper }
    let(:binding) { { chain_id: 7, definition_digest: 'a' * 64, revision: 'b' * 64, after_task_id: 100 } }

    around do |example|
      Legion::Settings.with_overlay(data: { tenant_id: tenant }) { example.run }
    end

    before do
      table(model: 'Chain', name: :chains) do
        primary_key :id
        String :name
        TrueClass :active, default: true
      end
      tasks.db.alter_table(:tasks) { add_column :idempotency_key, String }
      tasks.set_dataset(:tasks)
      allow(tasks).to receive(:idempotency_key_for) { |key| Digest::SHA256.hexdigest(Legion::JSON.dump(key)) }
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])
      Legion::Data::Model::Chain.insert(id: 7, name: 'selected.workflow')
      route = workflow
      Legion::Data::Model::Relationship.where(id: route.relationship_id)
                                       .update(chain_id: 7, relationship_type: 'chain', allow_new_chains: false,
                                               options: Legion::JSON.dump({ after_task_id: 100 }))
      route.update(observation_binding: Legion::JSON.dump(binding))
      allow(wrapper).to receive(:status).with(relationship_id: route.relationship_id).and_return(success: true)
      allow(wrapper).to receive(:observation_binding).and_return(binding)
    end

    def bound_delivery(parent_id:, child_id:, parent_status: 'task.completed', child_status: 'task.completed', result: { value: 'retained' }, **)
      route = workflow
      target = Legion::Data::Model::Function[route.target_function_id]
      runner = Legion::Data::Model::Runner[target.runner_id]
      entry = { chain_id: 7, chain_name: 'selected.workflow', root_function_id: route.source_function_id,
                scope_kind: nil, scope_ref: nil, tenant_id: tenant, graph_revision: 'tasker-snapshot' }
      parent_claim = { attempt_id: "parent-#{parent_id}", execution_token: "parent-token-#{parent_id}" }
      tasks.insert(id: parent_id, function_id: route.source_function_id, status: parent_status, tenant_id: tenant,
                   results: Legion::JSON.dump(result), payload: Legion::JSON.dump({ entry_binding: entry, execution: parent_claim }))
      key = "task:#{parent_id}:relationship:#{route.relationship_id}:child:0"
      child_claim = { attempt_id: "child-#{child_id}", execution_token: "child-token-#{child_id}" }
      options = { args: result, function_id: target.id, relationship_id: route.relationship_id,
                  runner_class: runner.namespace, function: target.name, parent_id: parent_id,
                  master_id: parent_id, chain_id: 7 }
      tasks.insert(id: child_id, parent_id: parent_id, master_id: parent_id, function_id: target.id,
                   relationship_id: route.relationship_id, status: child_status, tenant_id: tenant,
                   function_args: Legion::JSON.dump(result), idempotency_key: tasks.idempotency_key_for(key),
                   payload: Legion::JSON.dump({ entry_binding: entry, child_index: 0, options: options, execution: child_claim }))
      { task: tasks[child_id], parent: tasks[parent_id], key: key, runner: runner.namespace, function: target.name,
        attempt_id: child_claim[:attempt_id], execution_token: child_claim[:execution_token] }
    end

    def restored_legacy_review_binding
      route = review_route
      edge = Legion::Data::Model::Relationship[route.relationship_id]
      after = edge.values.slice(*wrapper::RELATIONSHIP_RECEIPT_FIELDS).merge(
        chain_id: 7, relationship_type: 'chain', allow_new_chains: false, active: true, status: 'active',
        options: Legion::JSON.dump({ after_task_id: 100 })
      )
      before = after.merge(chain_id: nil, relationship_type: 'synapse_review', allow_new_chains: true, active: false, status: 'inactive',
                           options: Legion::JSON.dump({ after_task_id: 0 }))
      edge.update(before.merge(active: true, status: 'active').except(:id))
      Legion::Data::Model::Chain.where(id: 7).update(name: 'gaia.workflow.review', active: false)
      receipt = { success: true, relationship_ids: [edge.id], chain_id: 7, active: true, definition_digest: 'a' * 64, revision: 'b' * 64,
                  adopted_before: [{ before: before, after: after }] }
      route.update(observation_binding: Legion::JSON.dump(binding), install_receipt: Legion::JSON.dump(receipt))
      [route, edge, receipt]
    end

    context 'when the bound child reviews the complete Executive ready receipt' do
      let(:workflow) { review_route }
      # Executive WorkCycle#goal_receipt after the real Initiative verify stage.
      let(:executive_ready) { { success: true, status: 'ready', initiative: { status: 'ready', stage: 'verify' } } }

      before do
        allow(wrapper).to receive(:status).with(relationship_id: workflow.relationship_id)
                                          .and_return(success: true, synapse_id: workflow.id, after_task_id: 100)
      end

      it 'preserves the full receipt and admits one observation across repeated deliveries without premature credit' do
        job = bound_delivery(parent_id: 101, child_id: 102, child_status: 'task.running', result: executive_ready)
        original = [job[:parent].results, job[:task].function_args, job[:task].payload]
        2.times { expect(assess(job: job)).to eq(success: true, measured: false, checks: [], recoveries: []) }
        expect(signals.where(task_id: 102).count).to eq(1)
        expect(signals.first(task_id: 102).downstream_outcome).to be_nil
        expect(workflow.refresh.confidence).to eq(0.7)
        expect([job[:parent].refresh.results, job[:task].refresh.function_args, job[:task].payload]).to eq(original)

        job[:parent].update(results: Legion::JSON.dump(executive_ready.merge(initiative: { status: 'drafted', stage: 'work' })))
        expect(assess(job: job)).to include(success: false, reason: :unverified_review)
        expect(signals.where(task_id: 102).count).to eq(1)
        expect(workflow.refresh.confidence).to eq(0.7)
      end

      it 'holds mismatched child arguments and unknown or contradictory ready receipts' do
        job = bound_delivery(parent_id: 101, child_id: 102, child_status: 'task.running', result: executive_ready)
        legacy = { success: true, status: 'ready' }
        job[:task].update(function_args: Legion::JSON.dump(legacy))
        payload = Legion::JSON.load(job[:task].payload)
        job[:task].update(payload: Legion::JSON.dump(payload.merge(options: payload[:options].merge(args: legacy))))
        expect(assess(job: job)).to include(success: false, reason: :unverified_review)
        [executive_ready.merge(initiative: { status: 'ready', stage: 'work' }),
         executive_ready.merge(success: false), executive_ready.merge(raw: 'unrecognized'),
         executive_ready.merge(status: 'planned'), executive_ready.merge(initiative: 'ready'),
         executive_ready.merge(initiative: { status: 'blocked', stage: 'verify' }),
         executive_ready.merge(initiative: { status: 'ready', stage: 'verify', reason: 'missing_review' })].each do |receipt|
          job[:parent].update(results: Legion::JSON.dump(receipt))
          job[:task].update(function_args: Legion::JSON.dump(receipt))
          payload = Legion::JSON.load(job[:task].payload)
          job[:task].update(payload: Legion::JSON.dump(payload.merge(options: payload[:options].merge(args: receipt))))
          expect(assess(job: job)).to include(success: false, reason: :unverified_review)
        end
        expect(signals.count).to eq(0)
        expect(workflow.refresh.confidence).to eq(0.7)
      end
    end

    it 'correlates four deliveries to one child signal and one credit' do
      job = bound_delivery(parent_id: 101, child_id: 102)
      evidence = integration.observation(task_id: job[:task].id, attempt_id: job[:attempt_id], execution_token: job[:execution_token])
      expect(evidence).to include(parent_id: 101, task_id: 102, evaluation_key: job[:key])

      claims = Array.new(4) do
        integration.record_outcome(task_id: 102, outcome: :success, status: 'task.completed',
                                   runner_class: job[:runner], function: job[:function],
                                   attempt_id: job[:attempt_id], execution_token: job[:execution_token])
      end

      expect(claims).to eq([{ recorded: 1 }, { recorded: 0 }, { recorded: 0 }, { recorded: 0 }])
      expect(signals.where(task_id: 102).count).to eq(1)
      expect(signals.first(task_id: 102).values).to include(evaluation_key: job[:key], downstream_outcome: 'success')
      expect(workflow.refresh.confidence).to be_within(0.00001).of(0.72)
      expect(integration.recover_outcomes(limit: 4)).to eq(recorded: 0)
    end

    it 'scores an existing observation only after the child commits the matching outcome' do
      job = bound_delivery(parent_id: 101, child_id: 102, child_status: 'task.running')
      target = { task_id: job[:task].id, runner_class: job[:runner], function: job[:function] }
      expect(integration.record_observation!(**target)).to include(recorded: true)
      signal = signals.first(task_id: job[:task].id)

      { success: 'task.completed', failed: 'task.failed', skipped: 'task.skipped' }.each do |outcome, status|
        expect(integration.record_outcome(**target, outcome: outcome, status: status)).to eq(recorded: 0)
      end
      expect(signal.refresh.downstream_outcome).to be_nil
      expect(workflow.refresh.confidence).to eq(0.7)

      job[:task].update(status: 'task.completed')
      expect(integration.record_outcome(**target, outcome: :failed, status: 'task.failed')).to eq(recorded: 0)
      expect(integration.recover_outcomes(limit: 1)).to eq(recorded: 1)
      expect(integration.record_outcome(**target, outcome: :success, status: 'task.completed')).to eq(recorded: 0)
      expect(signal.refresh.downstream_outcome).to eq('success')
      expect(signals.where(task_id: job[:task].id).count).to eq(1)
      expect(workflow.refresh.confidence).to be_within(0.00001).of(0.72)
    end

    it 'persists the original complete Loader receipt while enrolling the bound route' do
      route = workflow
      edge = Legion::Data::Model::Relationship[route.relationship_id]
      receipt = {
        success:           true,
        relationship_ids:  [edge.id],
        chain_id:          7,
        active:            true,
        definition_digest: 'a' * 64,
        revision:          'b' * 64,
        adopted_before:    [{ before: { id: edge.id, chain_id: nil, active: false },
                              after:  { id: edge.id, chain_id: 7, active: true } }]
      }
      validated = {
        success:         true,
        row:             edge.values.except(:created, :updated),
        install_receipt: receipt,
        binding:         binding
      }
      allow(wrapper).to receive(:validated_install_receipt).with(relationship_id: edge.id, receipt: receipt).and_return(validated)

      result = wrapper.enroll(relationship_id: edge.id, install_receipt: receipt)

      expect(result).to include(success: true, enrolled: true, changed: true, synapse_id: route.id)
      expect(route.refresh.install_receipt).to eq(Legion::JSON.dump(receipt))
      expect(wrapper.install_receipt(synapse: route.values)).to eq(receipt)
    end

    it 'clears only a receipt-verified stale binding after native legacy restoration' do
      route, edge, receipt = restored_legacy_review_binding
      loader = double('workflow_loader')
      allow(wrapper).to receive(:native_workflow_loader).and_return(loader)
      allow(loader).to receive(:status).with('gaia.workflow.review', chain_id: 7)
                                       .and_return(success: true, chain_id: 7, active: false, relationships: [], revision: 'c' * 64)

      preview = wrapper.restore_legacy_binding(relationship_id: edge.id, receipt: receipt, expected_revision: 'c' * 64, dry_run: true)
      expect(preview).to include(success: true, changed: false, binding_cleared: true, dry_run: true)
      expect(route.refresh.observation_binding).to eq(Legion::JSON.dump(binding))

      result = wrapper.restore_legacy_binding(relationship_id: edge.id, receipt: receipt, expected_revision: 'c' * 64)
      expect(result).to include(success: true, changed: true, binding_cleared: true, dry_run: false)
      expect(route.refresh.observation_binding).to be_nil
      expect(route.install_receipt).to eq(Legion::JSON.dump(receipt))

      repeated = wrapper.restore_legacy_binding(relationship_id: edge.id, receipt: receipt, expected_revision: 'c' * 64)
      expect(repeated).to include(success: true, changed: false, binding_cleared: false, dry_run: false)
    end

    it 'refuses a stale binding restore when the native inactive chain revision differs' do
      route, edge, receipt = restored_legacy_review_binding
      loader = double('workflow_loader')
      allow(wrapper).to receive(:native_workflow_loader).and_return(loader)
      allow(loader).to receive(:status).with('gaia.workflow.review', chain_id: 7)
                                       .and_return(success: true, chain_id: 7, active: false, relationships: [], revision: 'd' * 64)

      result = wrapper.restore_legacy_binding(relationship_id: edge.id, receipt: receipt, expected_revision: 'c' * 64)

      expect(result).to include(success: false, reason: :unverified_legacy_restore, relationship_id: edge.id)
      expect(route.refresh.observation_binding).to eq(Legion::JSON.dump(binding))
    end

    it 'refuses a supplied receipt that differs from a persisted owner receipt' do
      route, edge, receipt = restored_legacy_review_binding
      route.update(install_receipt: Legion::JSON.dump(receipt.merge(revision: 'e' * 64)))
      loader = double('workflow_loader')
      allow(wrapper).to receive(:native_workflow_loader).and_return(loader)
      allow(loader).to receive(:status).with('gaia.workflow.review', chain_id: 7)
                                       .and_return(success: true, chain_id: 7, active: false, relationships: [], revision: 'c' * 64)

      result = wrapper.restore_legacy_binding(relationship_id: edge.id, receipt: receipt, expected_revision: 'c' * 64)

      expect(result).to include(success: false, reason: :unverified_legacy_restore, relationship_id: edge.id)
      expect(route.refresh.observation_binding).to eq(Legion::JSON.dump(binding))
    end

    it 'refuses old, uncommitted, cancelled, wrong-attempt, wrong-chain and wrong-tenant children' do
      old = bound_delivery(parent_id: 99, child_id: 102)
      uncommitted = bound_delivery(parent_id: 103, child_id: 104, parent_status: 'task.running')
      cancelled = bound_delivery(parent_id: 105, child_id: 106)
      cancelled[:task].update(cancelled_at: Time.now)
      wrong_chain = bound_delivery(parent_id: 107, child_id: 108)
      payload = Legion::JSON.load(wrong_chain[:task][:payload])
      wrong_chain[:task].update(payload: Legion::JSON.dump(payload.merge(entry_binding: payload[:entry_binding].merge(chain_id: 8))))
      wrong_tenant = bound_delivery(parent_id: 109, child_id: 110)
      wrong_tenant[:task].update(tenant_id: 'other')
      wrong_attempt = bound_delivery(parent_id: 111, child_id: 112)

      [old, uncommitted, cancelled, wrong_chain, wrong_tenant].each do |job|
        expect(integration.observation(task_id: job[:task].id)).to be_nil
        expect(integration.record_outcome(task_id: job[:task].id, outcome: :success, status: 'task.completed',
                                          runner_class: job[:runner], function: job[:function])).to eq(recorded: 0)
      end
      expect(integration.observation(task_id: wrong_attempt[:task].id, attempt_id: 'wrong')).to be_nil
      expect(signals.count).to eq(0)
    end

    it 'serializes duplicate event credit and withholds credit from an overlapping legacy signal' do
      job = bound_delivery(parent_id: 101, child_id: 102)
      gate = Queue.new
      threads = Array.new(4) do
        Thread.new do
          gate.pop
          Legion::Settings.with_overlay(data: { tenant_id: tenant }) do
            integration.record_outcome(task_id: job[:task].id, outcome: :success, status: 'task.completed',
                                       runner_class: job[:runner], function: job[:function],
                                       attempt_id: job[:attempt_id], execution_token: job[:execution_token])
          end
        end
      end
      4.times { gate << true }
      expect(threads.map(&:value).sum { |claim| claim[:recorded] }).to eq(1)
      expect(signals.where(task_id: job[:task].id).count).to eq(1)
      expect(workflow.refresh.confidence).to be_within(0.00001).of(0.72)

      overlap = signals.create(synapse_id: workflow.id, task_id: job[:task].id, evaluation_key: 'legacy:overlap',
                               target_runner_class: job[:runner], target_function: job[:function],
                               passed_attention: true, transform_success: true, success_credit_pending: true)
      expect(integration.record_outcome(task_id: job[:task].id, outcome: :success, status: 'task.completed',
                                        runner_class: job[:runner], function: job[:function])).to eq(recorded: 1)
      expect(overlap.refresh.downstream_outcome).to eq('success')
      expect(workflow.refresh.confidence).to be_within(0.00001).of(0.72)
    end
  end

  context 'when the owned workflow policy is used directly' do
    let(:policy) { Legion::Extensions::Synapse::Workflow::GaiaReview }
    let(:registered_review) do
      route = review_route
      Legion::Data::Model::Runner.each do |runner|
        name = runner.namespace.split('::').last.gsub(/([a-z])([A-Z])/, '\1_\2').downcase
        Legion::Data::Model::Runner.where(id: runner.id).update(name: name, queue: name, routing_key: "synapse.#{name}")
        Legion::Data::Model::Extension.where(id: runner.extension_id)
                                      .update(namespace: runner.namespace.partition('::Runners::').first, exchange: 'synapse')
      end
      route
    end

    around do |example|
      Legion::Settings.with_overlay(data: { tenant_id: nil }) { example.run }
    end

    before do
      DB.alter_table(:extensions) do
        add_column :namespace, String
        add_column :tenant_id, String
        add_column :exchange, String
      end
      DB.alter_table(:runners) do
        add_column :name, String
        add_column :tenant_id, String
        add_column :queue, String
        add_column :routing_key, String
      end
      DB.alter_table(:functions) { add_column :tenant_id, String }
      Legion::Data::Model::Extension.set_dataset(:extensions)
      Legion::Data::Model::Runner.set_dataset(:runners)
      Legion::Data::Model::Function.set_dataset(:functions)
    end

    it 'reads existing status and history without Tasker registration or graph/enrollment writes' do
      route = registered_review
      edge = Legion::Data::Model::Relationship[route.relationship_id]
      before = [edge.values.dup, route.values.dup, signals.count]

      expect(policy.new(mode: :status).call).to include(success: true, status: :enabled, changed: false,
                                                        relationship_id: edge.id, synapse_id: route.id)
      expect(policy.new(mode: :history).call).to include(success: true, reviews: [], challenges: [])
      expect([edge.refresh.values, route.refresh.values, signals.count]).to eq(before)
    end

    it 'projects only retained owner scope and previews an explicit future scope without changing the original options' do
      route = registered_review
      edge = Legion::Data::Model::Relationship[route.relationship_id]
      table(model: 'Chain', name: :chains) do
        primary_key :id
        String :name
        TrueClass :active, default: true
      end
      Legion::Data::Model::Chain.insert(id: 7, name: 'gaia.workflow.review')
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])
      expect(policy.new(mode: :status).call).to include(scope_kind: nil)
      result = policy.new(mode: :enable, dry_run: true).call(chain_id: 7, relationship_ids: [edge.id], scope_kind: 'partnership')
      expect(result[:conversion][:definition]).to include(scope_kind: 'partnership')
      expect(policy.new(mode: :status).call).to include(scope_kind: nil)

      retained = { chain_id: 7, chain_name: 'gaia.workflow.review', root_function_id: edge.trigger_id,
                   scope_kind: 'partnership', scope_ref: 'original-owner-scope', tenant_id: nil, graph_revision: 'original-operational-revision',
                   after_task_id: 0 }
      edge.update(chain_id: 7, relationship_type: 'chain', allow_new_chains: false, options: Legion::JSON.dump(retained))
      route.update(observation_binding: Legion::JSON.dump({ chain_id: 7, definition_digest: 'a' * 64, revision: 'b' * 64, after_task_id: 0 }))
      allow(Legion::Extensions::Synapse::Helpers::RelationshipWrapper).to receive(:observation_binding)
        .and_return(chain_id: 7, definition_digest: 'a' * 64, revision: 'b' * 64, after_task_id: 0)
      before = edge.values.dup
      expect(policy.new(mode: :status).call).to include(scope_kind: 'partnership')
      expect(policy.new(mode: :history).call).to include(scope_kind: 'partnership')
      result = policy.new(mode: :enable, dry_run: true).call(chain_id: 7, relationship_ids: [edge.id], scope_kind: 'partnership')
      expect(result[:conversion][:definition][:relationships].first[:options]).to eq(retained)
      conflict = policy.new(mode: :enable, dry_run: true).call(chain_id: 7, relationship_ids: [edge.id], scope_kind: 'different')
      expect(conflict).to include(success: false, conflicts: [:definition])
      expect(edge.refresh.values).to eq(before)
    end

    it 'reports the missing native Loader and retains the same row and history' do
      edge = Legion::Data::Model::Relationship[registered_review.relationship_id]
      before = edge.values.dup
      expect { policy.new(mode: :disable).call }.to raise_error(policy::Conflict, /Loader is unavailable/)
      expect(edge.refresh.values).to eq(before)

      edge.update(active: false, status: 'inactive')
      before = edge.values.dup
      expect { policy.new(mode: :enable).call }.to raise_error(policy::Conflict, /Loader is unavailable/)
      expect(policy.new(mode: :enable, dry_run: true).call).to include(status: :disabled, action: :enable, changed: false)
      expect(edge.refresh.values).to eq(before)
    end

    it 'reports unavailable history instead of inventing an empty successful observation' do
      registered_review
      Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { enabled: false } } }) do
        expect { policy.new(mode: :history).call }.to raise_error(policy::Conflict, /history is unavailable/)
      end
    end

    it 'delegates a receipt-verified legacy binding restore without graph writes' do
      route = registered_review
      edge = Legion::Data::Model::Relationship[route.relationship_id]
      receipt = { success: true, chain_id: 7, relationship_ids: [edge.id] }
      expected_revision = 'c' * 64
      restore = { success: true, changed: false, binding_cleared: true, relationship_id: edge.id, synapse_id: route.id,
                  chain_id: 7, revision: expected_revision, dry_run: true }
      before = [edge.values.dup, route.values.dup]
      allow(Legion::Extensions::Synapse::Helpers::RelationshipWrapper).to receive(:restore_legacy_binding)
        .with(relationship_id: edge.id, receipt: receipt, expected_revision: expected_revision, dry_run: true).and_return(restore)

      result = policy.new(mode: :restore, dry_run: true).call(expected_revision: expected_revision, install_receipt: receipt)

      expect(result).to include(**restore, name: 'gaia.workflow.review', status: :proposed, action: :restore)
      expect([edge.refresh.values, route.refresh.values]).to eq(before)
    end
  end

  context 'when a registered Tasker relationship declares rules' do
    let(:integration) { Legion::Extensions::Synapse::Integration }
    let(:edge) { Legion::Data::Model::Relationship[workflow.relationship_id] }
    let(:mapping) { Legion::JSON.dump({ synapse_id: 3 }) }
    let(:conditions) { Legion::JSON.dump({ all: [{ fact: 'results.included', operator: 'equal', value: true }] }) }

    before do
      edge.update(conditions: conditions, transformation: mapping, engine: 'static')
      workflow.update(attention: conditions, transform: Legion::JSON.dump({ engine: 'static', template: mapping }))
    end

    def evaluate_task(index:, included: true)
      integration.evaluate_relationship(relationship_id: edge.id, payload: { included: included, nested: { synapse_id: 7 } },
                                        original_args: { scheduled: true }, evaluation_key: "task:#{index}:relationship:#{edge.id}:child:0")
    end

    it 'executes the declared mapping exactly once as three failures lower confidence into filter mode' do
      transformer = Legion::Extensions::Transformer::Client.new
      allow(Legion::Extensions::Transformer::Client).to receive(:new).and_return(transformer)
      expect(transformer).to receive(:transform).with(hash_including(engine: :static, transformation: mapping)).exactly(4).times.and_call_original
      3.times do |index|
        task = evaluate_task(index: index + 1)
        expect(task).to include(allowed: true, transformed: true, result: { synapse_id: 3 })
        target = { task_id: index + 2, runner_class: destination, function: 'submit' }
        integration.attach_task(signal_id: task.fetch(:signal_id), **target)
        expect(integration.record_outcome(**target, outcome: :failed)).to eq(recorded: 1)
        expect(integration.record_outcome(**target, outcome: :failed)).to eq(recorded: 0)
      end
      expect(workflow.refresh.confidence).to eq(0.55)
      task = evaluate_task(index: 4)
      expect(task).to include(mode: :filter, transformed: true, allowed: true, result: { synapse_id: 3 })
      expect(evaluate_task(index: 4)).to eq(task)
      expect(workflow.refresh.confidence).to eq(0.55)
      expect(signals.count).to eq(4)
    end

    it 'keeps declared conditions and transformations active in observe mode without enabling learned changes' do
      workflow.update(confidence: 0.1, attention: nil, transform: Legion::JSON.dump({ engine: 'jsonpath', template: '$.results.nested' }))
      expect(evaluate_task(index: 1, included: false)).to include(mode: :observe, allowed: false, transformed: false)
      expect(evaluate_task(index: 2)).to include(mode: :observe, allowed: true, transformed: true, result: { synapse_id: 3 })
      expect(workflow.refresh.confidence).to eq(0.1)
      expect(proposals.count).to eq(0)
      expect(signals.order(:id).select_map(:passed_attention)).to eq([false, true])
    end

    it 'keeps a low confidence learned rule dormant when the relationship has no rule of its own' do
      edge.update(conditions: nil, transformation: nil, engine: nil)
      workflow.update(confidence: 0.1)
      expect(client.mutate(synapse_id: workflow.id, mutation_type: 'transform_adjusted',
                           changes: { transform: Legion::JSON.dump({ engine: 'jsonpath', template: '$.results.nested' }) },
                           trigger: 'gaia')).to include(success: true)
      expect(evaluate_task(index: 1, included: false)).to include(mode: :observe, allowed: true, transformed: false)
      workflow.update(confidence: 0.55)
      expect(evaluate_task(index: 2)).to include(mode: :filter, allowed: true, transformed: false)
      workflow.update(confidence: 0.6)
      expect(evaluate_task(index: 3)).to include(mode: :transform, allowed: true, transformed: true, result: { synapse_id: 7 })
    end

    it 'takes the registered mapping over an earlier learned change and replays a saved decision without recomputing it' do
      workflow.update(transform: Legion::JSON.dump({ template: '$.results.nested', engine: 'jsonpath' }))
      first = evaluate_task(index: 1)
      expect(first).to include(result: { synapse_id: 3 })
      edge.update(transformation: '$.results.nested', engine: 'jsonpath')
      expect(evaluate_task(index: 1)).to eq(first)
      expect(evaluate_task(index: 2)).to include(result: { synapse_id: 7 })
      expect(signals.count).to eq(2)
    end
    it 'does not reapply cleared declarations while replaying a recorded decision' do
      first = evaluate_task(index: 1)
      expect(first).to include(result: { synapse_id: 3 })

      edge.update(transformation: nil, engine: nil)
      expect(evaluate_task(index: 2)).to include(allowed: true, transformed: false,
                                                 result: { included: true, nested: { synapse_id: 7 } })
      edge.update(conditions: nil)
      expect(evaluate_task(index: 3, included: false)).to include(allowed: true, transformed: false)
      expect(evaluate_task(index: 1)).to eq(first)
    end

    it 'holds the child if the declared transformer cannot run, including in observe mode' do
      workflow.update(confidence: 0.1)
      allow(Legion::Extensions::Transformer::Client).to receive(:new).and_return(nil)
      expect(evaluate_task(index: 1)).to include(mode: :observe, allowed: false, transformed: false, error: 'transformer unavailable')
      expect(signals.count).to eq(0)
      expect(workflow.refresh.confidence).to eq(0.1)
    end

    it 'never forwards a stored mapping to a different destination or an inactive relationship' do
      first = evaluate_task(index: 1)
      expect(first).to include(allowed: true, result: { synapse_id: 3 })
      edge.update(action_id: workflow.source_function_id)
      expect(evaluate_task(index: 1)).to include(allowed: false, reason: :stale_relationship)
      edge.update(action_id: workflow.target_function_id, active: false)
      expect(evaluate_task(index: 2)).to include(allowed: false, reason: :stale_relationship)
      edge.update(active: true)
      expect(evaluate_task(index: 1)).to eq(first)
      expect(signals.count).to eq(1)
    end

    it 'keeps a proposed replacement diagnostic and allows a learned rule for an undeclared field' do
      candidate = { template: '$.results.nested', engine: 'jsonpath' }
      transformer = double('transformer', transform: { success: true, result: candidate })
      result = client.propose_reactive(synapse: workflow, signal_id: nil, payload: {}, attention_result: { passed: true },
                                       transform_result: { success: false, error: 'validation failed' }, transformer_client: transformer)
      expect(result[:proposals]).to contain_exactly(a_kind_of(Hash))
      expect(result[:proposals].first).to include(proposal_type: 'transform_mutation', challenge_state: 'review_only')
      expect(client.pending_challenges).to be_empty

      edge.update(conditions: nil)
      expect(client.mutate(synapse_id: workflow.id, mutation_type: 'attention_adjusted',
                           changes: { attention: conditions }, trigger: 'gaia')).to include(success: true, version: 2)
      expect(evaluate_task(index: 1, included: false)).to include(allowed: false, transformed: false)
    end

    it 'cannot apply an old automatic proposal to override a declared mapping or change its version' do
      change = Legion::JSON.dump({ template: '$.results.nested', engine: 'jsonpath' })
      proposal = proposals.create(synapse_id: workflow.id, proposal_type: 'transform_mutation', trigger: 'reactive',
                                  output: change, status: 'auto_accepted', challenge_state: 'challenged')
      expect(client.apply_proposal(proposal_id: proposal.id)).to include(success: false, reason: :relationship_rule)
      expect(proposal.refresh).to have_attributes(challenge_state: 'review_only', status: 'pending')
      expect(client.run_challenge_cycle).to include(applied: 0)
      expect(client.mutate(synapse_id: workflow.id, mutation_type: 'attention_adjusted',
                           changes: { attention: '{}' }, trigger: 'gaia')).to include(success: false, reason: :relationship_rule)
      expect(workflow.refresh.version).to eq(1)
      expect(workflow.mutations).to be_empty
      expect(evaluate_task(index: 1)).to include(result: { synapse_id: 3 })
    end
  end

  context 'when a review child reports a terminal outcome' do
    let(:bridge) { Legion::Extensions::Synapse::Integration }
    let(:target) { { task_id: review[:task].id, runner_class: described_class.name, function: 'review_workflow' } }

    before { review[:signal].update(success_credit_pending: true) }

    it 'withholds credit for an empty completion and accepts one later exception' do
      review[:task].update(status: 'task.completed', results: nil)
      expect(bridge.record_outcome(**target, outcome: :success, status: 'task.completed')).to eq(recorded: 1)
      expect(review[:signal].refresh.downstream_outcome).to eq('unverified')
      expect(review_route.refresh.confidence).to eq(0.7)
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 0)
      expect(bridge.record_outcome(**target, outcome: :failed, status: 'task.exception')).to eq(recorded: 1)
      expect(bridge.record_outcome(**target, outcome: :failed, status: 'task.exception')).to eq(recorded: 0)
      expect(bridge.record_outcome(**target, outcome: :success, status: 'task.completed')).to eq(recorded: 0)
      expect(review[:signal].refresh.downstream_outcome).to eq('failed')
      expect(review_route.refresh.confidence).to be_within(0.000001).of(0.65)
      expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true)[:reviews]).to be_empty
    end

    it 'never overwrites a claimed exception with an empty completion' do
      review[:task].update(status: 'task.exception')
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 1)
      review[:task].update(status: 'task.completed', results: nil)
      expect(bridge.record_outcome(**target, outcome: :success, status: 'task.completed')).to eq(recorded: 0)
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 0)
      expect(review[:signal].refresh.downstream_outcome).to eq('failed')
      expect(review_route.refresh.confidence).to be_within(0.000001).of(0.65)
    end

    it 'keeps a held result out of the next bounded sweep without starving a real idle review' do
      review[:task].update(status: 'task.completed', results: Legion::JSON.dump({ success: true }))
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 1)
      expect(review[:signal].refresh.downstream_outcome).to eq('unverified')
      job = delivery(route: review_route, status: 'task.queued')
      job[:signal].update(success_credit_pending: true)
      result = assess(job: job)
      expect(result).to include(success: true, measured: false, checks: [], recoveries: [])
      job[:task].update(status: 'task.completed', results: Legion::JSON.dump(result))
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 1)
      expect(job[:signal].refresh.downstream_outcome).to eq('success')
      expect(review_route.refresh.confidence).to eq(0.72)
      review[:task].update(status: 'task.exception')
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 1)
      expect(review_route.refresh.confidence).to be_within(0.000001).of(0.67)
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 0)
    end

    it 'waits for the stored result before crediting a measured review' do
      expect(bridge.record_outcome(**target, outcome: :success, status: 'task.completed')).to eq(recorded: 0)
      expect(review[:signal].refresh.downstream_outcome).to be_nil
      2.times { failure }
      result = assess
      expect(result).to include(success: true, measured: true, through_signal_id: be > review[:signal].id)
      review[:task].update(status: 'task.completed', results: Legion::JSON.dump(result))
      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 1)
      expect(review[:signal].refresh.downstream_outcome).to eq('success')
      expect(review_route.refresh.confidence).to eq(0.72)
    end
    it 'passes an out-of-window review without crediting it when recovery is bounded' do
      review[:task].update(status: 'task.completed', results: nil)
      review[:signal].update(created_at: Time.now - 604_801)
      ordinary = delivery(route: workflow, status: 'task.queued')
      ordinary[:task].update(status: 'task.completed')

      expect(bridge.recover_outcomes(limit: 1)).to eq(recorded: 1)
      expect(ordinary[:signal].refresh.downstream_outcome).to eq('success')
      expect(review[:signal].refresh.downstream_outcome).to be_nil
    end
  end

  context 'when the selected workflow measures a source change' do
    let(:collector) { 'Legion::Extensions::Github::Runners::TechnicalEvents' }
    let(:canary) { 'Legion::Extensions::Eval::Canary::Runners::Technical' }
    let(:route) do
      trigger = register(extension: 'github', runner: collector, function: 'collect')
      action = register(extension: 'eval_canary', runner: canary, function: 'evaluate_change')
      enroll(trigger: trigger, action: action, name: 'github.technical.eval', relationship_type: 'technical_canary')
    end
    let(:integration) { Legion::Extensions::Synapse::Integration }

    context 'with independently recorded issue evidence' do
      let(:opened_at) { '2023-01-01T00:00:00Z' }
      let(:merged_at) { '2023-01-03T00:00:00Z' }
      let(:closed_at) { '2023-01-03T00:00:01Z' }

      around do |example|
        Legion::Settings.with_overlay(data: { tenant_id: tenant }) { example.run }
      end

      before { review_route }

      def reference_event(number:, issue: nil, reopened: nil, occurred_at: merged_at, repository: 'Example/widgets', open_issue: number == 1)
        source = "github:#{repository}:#{open_issue ? 'issue' : 'pull'}:#{number}"
        revision = open_issue ? (reopened || opened_at) : number.to_s(16).rjust(40, '0')
        event = { source: 'github', repository: repository, number: number, source_id: source, revision: revision, event_id: "#{source}:#{revision}" }
        return event.merge(state: 'OPEN', kind: 'open_issue', occurred_at: revision, created_at: opened_at, reopened_at: reopened) if open_issue

        closer = { repository: repository, number: number, sha: revision, at: closed_at }
        entries = Array(issue).map do |id|
          { number: id, state: 'CLOSED', state_reason: 'COMPLETED', created_at: opened_at, closed_at: closed_at, closer: closer }
        end
        links = { truncated: false, observed_at: closed_at, issues: entries }
        event.merge(state: 'MERGED', kind: 'merged_pull_request', occurred_at: occurred_at, closes: Array(issue), issue_links: links,
                    head_sha: 'a' * 40, checks: { passed: 2, failed: 0, pending: 0, skipped: 0 })
      end

      def record_reference(origin: 'screened', recorded: origin, **)
        event = reference_event(**)
        event[:origin_status] = origin unless origin == :legacy
        payload = { success: true, repository: event[:repository], events: [event] }
        root = tasks.create(function_id: route.source_function_id, status: 'task.completed', tenant_id: tenant, results: Legion::JSON.dump(payload))
        key = "task:#{root.id}:relationship:#{route.relationship_id}:child:0"
        result = integration.evaluate_relationship(relationship_id: route.relationship_id, payload: payload, evaluation_key: key)
        return unless result[:allowed]

        measured = event[:state] == 'MERGED'
        child = tasks.create(parent_id: root.id, master_id: root.id, relationship_id: route.relationship_id, function_id: route.target_function_id,
                             function_args: root.results, tenant_id: tenant, status: measured ? 'task.completed' : 'task.skipped')
        verdict = event.merge(task_id: child.id, parent_id: root.id, relationship_id: route.relationship_id,
                              case_id: event[:source_id], candidate_id: event[:revision], evidence_id: event[:event_id],
                              verified: measured, success: measured, score: measured ? 1.0 : nil, status: child.status)
        verdict[:reason] = 'open_issue' unless measured
        recorded == :legacy ? verdict.delete(:origin_status) : verdict[:origin_status] = recorded
        child.update(results: Legion::JSON.dump(verdict))
        target = { task_id: child.id, runner_class: canary, function: 'evaluate_change' }
        integration.attach_task(signal_id: result[:signal_id], **target)
        integration.record_outcome(outcome: measured ? :success : :skipped, **target)
        child
      end

      def issue_rows
        Legion::Extensions::Synapse::Client.new.issue_reviews(tenant_id: tenant, limit: 20).fetch(:reviews)
      end

      # Keep receipt validation and the normal runner on SQLite. Only the
      # contended route selection needs PostgreSQL's SQL generation.
      def cycle_with_busy_route
        model = Legion::Extensions::Synapse::Data::Model::Synapse
        filters = { id: route.id, relationship_id: route.relationship_id, version: route.version, status: 'active' }
        postgres = Sequel.mock(host: :postgres, server_version: 170_000)
        selection = postgres.from(model.table_name).where(filters)
        RSpec::Mocks.with_temporary_scope do
          allow(model).to receive(:where).and_call_original
          allow(model).to receive(:where).with(filters).and_return(selection)
          client.run_challenge_cycle.tap do
            expect(postgres.sqls.grep(/FOR .*UPDATE/)).to contain_exactly(a_string_including('FOR NO KEY UPDATE SKIP LOCKED'))
          end
        end
      ensure
        postgres&.disconnect
      end

      def historical_key(task, scope: tenant, event_id: nil)
        payload = Legion::JSON.load(task.function_args)
        event = payload[:events].first
        owner = Digest::SHA256.hexdigest(Legion::JSON.dump([scope, event[:repository]], pretty: true))
        "github.technical.eval:#{owner}:#{Digest::SHA256.hexdigest(event_id || event[:event_id])}"
      end

      it 'keeps an exact earlier JSON scope factual and prevents a new signal on either replay path' do
        opening = record_reference(number: 1)
        client.run_challenge_cycle
        answer = record_reference(number: 2, issue: 1)
        client.run_challenge_cycle
        original = issue_rows.find { |row| row[:eligible_reference] }
        identity = original.slice(:proposal_id, :challenge_id, :source_signal_id, :signal_id, :source_task_id, :task_id)
        [opening, answer].each do |task|
          signal = signals.first(task_id: task.id)
          signal.update(evaluation_key: historical_key(task))
        end
        stored = signals.order(:id).all.map(&:values)
        prior = route.refresh.confidence
        expect(issue_rows).to include(include(**identity, status: 'verified_closure', challenge_outcome: 'correct',
                                                          origin_status: 'unverified', eligible_reference: false))
        [opening, answer].each do |task|
          key = "task:#{task.parent_id}:relationship:#{route.relationship_id}:child:0"
          result = integration.evaluate_relationship(relationship_id: route.relationship_id, payload: Legion::JSON.load(task.function_args),
                                                     evaluation_key: key)
          expect(result).to include(allowed: false, reason: :unverified_event)
        end
        expect(record_reference(number: 2, issue: 1)).to be_nil
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
        expect(signals.order(:id).all.map(&:values)).to eq(stored)
        expect(route.refresh.confidence).to eq(prior)
        expect(record_reference(number: 3)).not_to be_nil
      end

      it 'never restores a historical key from a different tenant, revision or partial digest' do
        source = record_reference(number: 1)
        client.run_challenge_cycle
        signal = signals.first(task_id: source.id)
        exact = historical_key(source)
        [historical_key(source, scope: 'other'), historical_key(source, event_id: 'different'), exact[0...-1], "#{exact}0"].each do |wrong|
          signal.update(evaluation_key: wrong)
          expect(issue_rows).to be_empty
        end
        signal.update(evaluation_key: exact)
        expect(issue_rows).to contain_exactly(include(status: 'open', source_origin_status: 'unverified', eligible_reference: false))
      end

      it 'does not use an unverified source or a partial origin pair for an issue forecast or confidence update' do
        record_reference(number: 1, origin: :legacy)
        record_reference(number: 2, origin: 'unverified')
        record_reference(number: 3, origin: 'screened', recorded: :legacy)
        record_reference(number: 4, origin: :legacy, recorded: 'screened')
        record_reference(number: 5, origin: true)
        record_reference(number: 6, origin: 'Screened')
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
        expect(route.refresh.confidence).to eq(0.7)
        expect(issue_rows).to be_empty
        expect(integration.recover_outcomes(limit: 10)).to include(recorded: 0)
      end

      it 'waits for a screened target, records the grade once and retains it on the next read' do
        source = record_reference(number: 2)
        client.run_challenge_cycle
        prior = record_reference(number: 3, issue: 4, origin: 'unverified')
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
        expect(verdicts.first.outcome).to be_nil
        actual = record_reference(number: 5, issue: 6)
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        answer = issue_rows.find { |row| row[:source_task_id] == source.id }
        expect(answer).to include(task_id: actual.id, eligible_reference: true, status: 'verified_closure', origin_status: 'screened',
                                  source_origin_status: 'screened', target_origin_status: 'screened', challenge_outcome: 'incorrect')
        expect(answer[:skipped_through_signal_id]).to eq(signals.first(task_id: prior.id).id)
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
        expect(issue_rows).to include(answer)
      end

      it 'preserves both ends of an existing closure and withdraws eligibility when either local recheck expires' do
        origin = double('loaded GitHub origin reader')
        stub_const('Legion::Extensions::Github::Helpers::TechnicalOrigin', origin)
        screened = []
        allow(origin).to receive(:read) do |event:, tenant_id:, parent_id:|
          expect(tenant_id).to eq(tenant)
          expect(event).not_to have_key(:origin_status)
          { origin_status: screened.include?(parent_id) ? 'screened' : 'unverified' }
        end
        opening = record_reference(number: 1, origin: :legacy)
        screened << opening.parent_id
        expect(client.run_challenge_cycle[:challenged]).to eq(1)
        target = record_reference(number: 2, issue: 1, origin: :legacy)
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
        screened << target.parent_id
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        result = issue_rows.find { |row| row[:source_task_id] == opening.id }
        expect(result).to include(eligible_reference: true, task_id: target.id, origin_status: 'screened')
        snapshot = verdicts[result[:challenge_id]].values.dup
        [opening.parent_id, target.parent_id].each do |parent_id|
          screened.delete(parent_id)
          history = issue_rows.find { |row| row[:challenge_id] == result[:challenge_id] }
          expect(history).to include(status: 'verified_closure', origin_status: 'unverified', eligible_reference: false,
                                     challenge_outcome: 'correct', source_task_id: opening.id, task_id: target.id)
          expect(client.run_challenge_cycle[:resolved]).to eq(0)
          screened << parent_id
        end
        expect(issue_rows).to include(result)
        expect(verdicts[result[:challenge_id]].values).to eq(snapshot)
        expect(route.refresh.confidence).to eq(0.7)
        expect(integration.recover_outcomes(limit: 10)).to include(recorded: 0)
      end

      it 'does not reuse one target when the origin of two pending changes expires in turn' do
        reader = double('local GitHub reader')
        stub_const('Legion::Extensions::Github::Helpers::TechnicalOrigin', reader)
        active = []
        allow(reader).to receive(:read) do |parent_id:, **|
          { origin_status: active.include?(parent_id) ? 'screened' : 'unverified' }
        end

        first = record_reference(number: 2, origin: :legacy)
        active << first.parent_id
        expect(client.run_challenge_cycle[:challenged]).to eq(1)
        second = record_reference(number: 3, origin: :legacy)
        active.replace([second.parent_id])
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
        answer = record_reference(number: 4, issue: 5, origin: :legacy)
        active << answer.parent_id
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        active.replace([first.parent_id, answer.parent_id])
        expect(client.run_challenge_cycle[:resolved]).to eq(0)

        active << second.parent_id
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        graded = issue_rows.select { |row| row[:challenge_outcome] }
        expect(graded.map { |row| row.values_at(:source_task_id, :task_id) }).to contain_exactly(
          [first.id, second.id], [second.id, answer.id]
        )
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
      end

      it 'leaves all questions on a busy route for the next cycle without claiming a vote' do
        first = record_reference(number: 1)
        second = record_reference(number: 1, repository: 'Example/second')
        expect(cycle_with_busy_route).to include(challenged: 0, resolved: 0)
        expect(proposals.count).to eq(0)
        expect(verdicts.count).to eq(0)

        expect(client.run_challenge_cycle).to include(challenged: 2, resolved: 0)
        expect(issue_rows.map { |row| row[:source_task_id] }).to contain_exactly(first.id, second.id)
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
      end

      it 'keeps a pending grade uncredited until the route is available and the same evidence is verified' do
        question = record_reference(number: 1)
        client.run_challenge_cycle
        answer = record_reference(number: 2, issue: 1)
        expect(cycle_with_busy_route).to include(challenged: 0, resolved: 0)
        expect(issue_rows).to contain_exactly(include(source_task_id: question.id, status: 'pending', eligible_reference: false))
        expect(verdicts.first.outcome).to be_nil

        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        expect(issue_rows.select { |row| row[:eligible_reference] }).to contain_exactly(
          include(source_task_id: question.id, task_id: answer.id, challenge_outcome: 'correct')
        )
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
      end

      it 'keeps open issues neutral and withdraws a verified reference on a later reopening' do
        opening = record_reference(number: 1)
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
        issuance = issue_rows.first
        expect(issuance).to include(source_task_id: opening.id, issue_number: 1, status: 'open', eligible_reference: false)
        expect(route.refresh.confidence).to eq(0.7)
        expect(client.issue_reviews(tenant_id: 'other')).to include(success: false, reviews: [])
        event = record_reference(number: 2, issue: 1)
        expect(issue_rows.first[:eligible_reference]).to be(false)
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        receipt = issue_rows.find { |row| row[:proposal_id] == issuance[:proposal_id] }
        expect(receipt).to include(task_id: event.id, challenge_outcome: 'correct', issue_number: 1,
                                   change_number: 2, eligible_reference: true, status: 'verified_closure', backfill: true)
        expect(client.review_proposal(proposal_id: receipt[:proposal_id], status: 'applied')).to include(success: false)
        expect(client.apply_proposal(proposal_id: receipt[:proposal_id])).to include(success: false)
        record_reference(number: 1, reopened: '2023-01-06T00:00:00Z')
        retained = issue_rows.find { |row| row[:proposal_id] == receipt[:proposal_id] }
        expect(retained).to include(eligible_reference: false, status: 'reopened')
        expect(verdicts[receipt[:challenge_id]].outcome).to eq('correct')
        expect(route.refresh.version).to eq(1)
      end

      it 'tests reference availability using a new parent once, separately from delivery success' do
        first = record_reference(number: 2)
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
        expect(record_reference(number: 2)).to be_nil
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
        held = record_reference(number: 3, issue: 4)
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 1)
        expect(issue_rows).to include(include(basis: 'next_measurement', source_task_id: first.id, task_id: held.id, issue_number: 4,
                                              prediction: 'insufficient', challenge_outcome: 'incorrect', eligible_reference: true))
        2.times { expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0) }
        expect(proposals.count).to eq(2)
        expect(verdicts.count).to eq(2)
        expect(client.report(synapse_id: route.id)).to include(failed_outcomes_24h: 0, successful_outcomes_24h: 2)
        original = Legion::JSON.load(held.results)
        held.update(results: Legion::JSON.dump(original.merge(issue_links: {})))
        expect(issue_rows.none? { |row| row[:eligible_reference] }).to be(true)
      end

      it 'does not grade known results, a disabled source or a withdrawn claim' do
        record_reference(number: 2)
        record_reference(number: 3, issue: 4)
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
        expect(issue_rows.first).to include(eligible_reference: false, status: 'pending')
        Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { issue_references: false } } }) do
          expect(issue_rows).to be_empty
          expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
        end
        record_reference(number: 5)
        proposals.first.update(status: 'rejected')
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
        expect(verdicts.order(:id).first.outcome).to be_nil
        expect(issue_rows.none? { |row| row[:eligible_reference] }).to be(true)
      end

      it 'does not issue two reference forecasts or grade both on the same held-out change' do
        record_reference(number: 2)
        expect(client.run_challenge_cycle[:challenged]).to eq(1)
        record_reference(number: 1)
        expect(client.run_challenge_cycle[:challenged]).to eq(1)
        linked = record_reference(number: 3, issue: 1)
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 1)
        unlinked = record_reference(number: 4)
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 1)
        decided = issue_rows.select { |row| row[:challenge_outcome] }
        expect(decided.map { |row| row[:task_id] }).to contain_exactly(linked.id, unlinked.id)
      end

      context 'when a later merge closes several issues' do
        let(:merged_at) { (Time.now.utc + 60).iso8601 }
        let(:closed_at) { (Time.iso8601(merged_at) + 1).iso8601 }

        it 'grades the most recent issued question once despite a newer unscreened opening' do
          record_reference(number: 1)
          expect(client.run_challenge_cycle[:challenged]).to eq(1)
          question = record_reference(number: 2, open_issue: true)
          record_reference(number: 3, open_issue: true, origin: 'unverified')
          expect(client.run_challenge_cycle[:challenged]).to eq(1)
          allow(Time).to receive(:now).and_return(Time.iso8601(closed_at) + 1)
          answer = record_reference(number: 4, issue: [1, 2, 3])
          expect(client.run_challenge_cycle[:resolved]).to eq(1)
          grade = issue_rows.select { |row| row[:challenge_outcome] }
          expect(grade).to contain_exactly(include(issue_number: 2, source_task_id: question.id, task_id: answer.id,
                                                   eligible_reference: true, challenge_outcome: 'correct', backfill: false))
          expect(Legion::Extensions::Synapse::Client.new.run_challenge_cycle[:resolved]).to eq(0)
          expect(issue_rows.select { |row| row[:challenge_outcome] }).to eq(grade)
        end
      end

      it 'keeps an unissued opening from consuming the next measurement between challenge cycles' do
        question = record_reference(number: 2)
        expect(client.run_challenge_cycle[:challenged]).to eq(1)
        record_reference(number: 1)
        answer = record_reference(number: 3, issue: 1)
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        expect(issue_rows).to include(include(basis: 'next_measurement', source_task_id: question.id, task_id: answer.id,
                                              eligible_reference: true, challenge_outcome: 'incorrect'))
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
      end

      it 'retains an issued reservation while its origin expires and after it returns' do
        reader = double('local GitHub reader')
        stub_const('Legion::Extensions::Github::Helpers::TechnicalOrigin', reader)
        expired = []
        allow(reader).to receive(:read) do |parent_id:, **|
          { origin_status: expired.include?(parent_id) ? 'unverified' : 'screened' }
        end
        record_reference(number: 2)
        client.run_challenge_cycle
        opening = record_reference(number: 1)
        client.run_challenge_cycle
        expired << opening.parent_id
        answer = record_reference(number: 3, issue: 1)
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
        expired.clear
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        expired << opening.parent_id
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
        expect(issue_rows.select { |row| row[:challenge_outcome] }).to contain_exactly(
          include(source_task_id: opening.id, task_id: answer.id, eligible_reference: false, challenge_outcome: 'correct')
        )
      end

      it 'retains an older grade when an unissued opening previously diverted an intervening merge' do
        source = record_reference(number: 2)
        client.run_challenge_cycle
        record_reference(number: 1, origin: 'unverified')
        intervening = record_reference(number: 3, issue: 1)
        answer = record_reference(number: 4)
        # Older versions left this merge out of the general question's evidence.
        intervening.update(cancelled_at: Time.now)
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        grade = issue_rows.find { |row| row[:source_task_id] == source.id }
        expect(grade).to include(task_id: answer.id, challenge_outcome: 'correct')
        intervening.update(cancelled_at: nil)
        expect(issue_rows).to include(grade)
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
      end

      it 'rotates equally active sources when there is room for one new question per pass' do
        repositories = %w[Example/first Example/second Example/third]
        Legion::Settings.with_overlay(extensions: { synapse: { proposals: { max_per_run: 1 } } }) do
          3.times do |index|
            repositories.each { |name| record_reference(number: index + 2, repository: name) }
            expect(client.run_challenge_cycle[:challenged]).to eq(1)
          end
        end
        expect(issue_rows.map { |row| row[:repository] }).to match_array(repositories)
      end

      it 'drains distinct open issues after a busy intake without grading previously known results' do
        Legion::Settings.with_overlay(extensions: { synapse: { proposals: { max_per_run: 1 } } }) do
          first = record_reference(number: 1)
          record_reference(number: 4, open_issue: true)
          revised = record_reference(number: 4, open_issue: true, reopened: '2023-01-02T00:00:00Z')
          record_reference(number: 5, open_issue: true)
          record_reference(number: 6, issue: 5)
          3.times { expect(Legion::Extensions::Synapse::Client.new.run_challenge_cycle).to include(challenged: 1, resolved: 0) }
          expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
          open_rows = issue_rows.select { |row| row[:basis] == 'observed_issue' }
          expect(open_rows.map { |row| row[:source_task_id] }).to contain_exactly(first.id, revised.id)
          expect(issue_rows).to all(include(eligible_reference: false))
          later = record_reference(number: 7, issue: 1)
          expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 1)
          expect(issue_rows.select { |row| row[:eligible_reference] }).to contain_exactly(include(issue_number: 1, task_id: later.id))
        end
      end

      it 'keeps the newer verified reference visible when older historical jobs arrive later' do
        Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { history_limit: 2, issue_scan_limit: 8 } } }) do
          original = record_reference(number: 2, occurred_at: '2023-01-02T00:00:00Z')
          client.run_challenge_cycle
          result = record_reference(number: 3, issue: 4)
          client.run_challenge_cycle
          3.times do |index|
            record_reference(number: 5 + index, occurred_at: '2022-12-01T00:00:00Z')
            client.run_challenge_cycle
          end
          receipt = client.issue_reviews(tenant_id: tenant, limit: 1).fetch(:reviews)
          expect(receipt).to contain_exactly(include(source_task_id: original.id, task_id: result.id, eligible_reference: true, backfill: true))
        end
      end

      it 'withdraws a superseded open revision before it can claim another result' do
        record_reference(number: 1)
        client.run_challenge_cycle
        first = issue_rows.first
        revised = record_reference(number: 1, reopened: '2023-01-02T00:00:00Z')
        client.run_challenge_cycle
        expect(issue_rows).to contain_exactly(include(source_task_id: revised.id, eligible_reference: false))
        record_reference(number: 2, issue: 1)
        expect(client.run_challenge_cycle[:resolved]).to eq(1)
        expect(verdicts[first[:challenge_id]].outcome).to be_nil
        expect(issue_rows.count { |row| row[:eligible_reference] }).to eq(1)
      end

      it 'rejects altered proposal evidence or votes without granting a new claim' do
        source = record_reference(number: 2)
        client.run_challenge_cycle
        row = issue_rows.first
        proposal = proposals[row[:proposal_id]]
        original = proposal.inputs
        proposal.update(inputs: Legion::JSON.dump(Legion::JSON.load(original).merge(issued_at: 1)))
        expect(issue_rows).to be_empty
        proposal.update(inputs: original)
        vote = verdicts[row[:challenge_id]]
        vote.update(verdict: 'abstain')
        expect(issue_rows).to be_empty
        vote.update(verdict: 'support')
        source.update(cancelled_at: Time.now)
        expect(issue_rows).to be_empty
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
      end
    end

    def measurement(number:, tenant_id: tenant, success: true, repository: 'Example/widgets', origin: 'screened')
      source = "github:#{repository}:pull:#{number}"
      revision = number.to_s(16).rjust(40, '0')
      checks = { passed: success ? 1 : 0, failed: success ? 0 : 1, pending: 0, skipped: 0 }
      event = { source: 'github', kind: 'merged_pull_request', repository: repository, number: number, head_sha: revision, checks: checks,
                source_id: source, revision: revision, event_id: "#{source}:#{revision}", origin_status: origin }
      event.delete(:origin_status) if origin == :legacy
      payload = { success: true, repository: repository, events: [event] }
      parent = tasks.create(function_id: route.source_function_id, status: 'task.completed', tenant_id: tenant_id, results: Legion::JSON.dump(payload))
      { relationship_id: route.relationship_id, payload: payload, evaluation_key: "task:#{parent.id}:relationship:#{route.relationship_id}:child:0" }
    end

    def score(number:, success:, verified: true, tenant_id: tenant, repository: 'Example/widgets', origin: 'screened')
      data = measurement(number: number, tenant_id: tenant_id, success: success, repository: repository, origin: origin)
      event = data.dig(:payload, :events, 0)
      decision = integration.evaluate_relationship(**data)
      parent = tasks.order(:id).last
      child = tasks.create(function_id: route.target_function_id, parent_id: parent.id, master_id: parent.id,
                           relationship_id: route.relationship_id, tenant_id: tenant_id, status: success ? 'task.completed' : 'task.failed',
                           function_args: parent.results)
      output = { success: success, verified: verified, case_id: event[:source_id], candidate_id: event[:revision], head_sha: event[:head_sha],
                 checks: event[:checks], task_id: child.id, parent_id: parent.id, relationship_id: route.relationship_id,
                 status: child.status, repository: repository, event_id: event[:event_id], evidence_id: event[:event_id], score: success ? 1 : 0 }
      output[:origin_status] = origin unless origin == :legacy
      yield(output, child) if block_given?
      child.update(results: Legion::JSON.dump(output))
      identity = { task_id: child.id, runner_class: canary, function: 'evaluate_change' }
      integration.attach_task(signal_id: decision.fetch(:signal_id), **identity)
      integration.record_outcome(outcome: success ? :success : :failed, **identity)
      child
    end

    it 'uses a compact two-field scope even if a JSON writer indents its default output' do
      owner = Legion::Extensions::Synapse::Helpers::TechnicalCanary
      { nil => '[null,"Example/widgets"]', 'team  name' => '["team  name","Example/widgets"]',
        'team "case"' => '["team \"case\"","Example/widgets"]' }.each do |tenant_id, bytes|
        expected = "github.technical.eval:#{Digest::SHA256.hexdigest(bytes)}:"
        expect(owner.scope(tenant_id: tenant_id, repository: 'Example/widgets')).to eq(expected)
      end
    end

    it 'holds a GitHub replay with a different stored result digest without adding or replacing a signal' do
      input = measurement(number: 22)
      result = integration.evaluate_relationship(**input)
      signal = signals[result.fetch(:signal_id)]
      decision = Legion::JSON.load(signal.evaluation_result)
      signal.update(evaluation_result: Legion::JSON.dump(decision.merge(result_digest: 'f' * 64)))
      snapshot = signal.values.dup
      expect(integration.evaluate_relationship(**input)).to include(allowed: false, reason: :unverified_event)
      expect(signals.count).to eq(1)
      expect(signal.refresh.values).to eq(snapshot)
    end

    it 'reuses the same Tasker decision, rejects a second parent for the same event, and separates tenants' do
      first = measurement(number: 7)
      prior = integration.evaluate_relationship(**first)
      expect(prior).to include(allowed: true, result: first[:payload])
      expect(integration.evaluate_relationship(**first)).to eq(prior)
      expect(integration.evaluate_relationship(**measurement(number: 7))).to include(allowed: false)
      expect(integration.evaluate_relationship(**measurement(number: 7, tenant_id: 'other'))).to include(allowed: true)
      expect(signals.count).to eq(2)
    end

    it 'rejects untracked inputs and prevents the canary from changing the measuring rule' do
      data = measurement(number: 8)
      expect(integration.evaluate_relationship(**data.except(:evaluation_key))).to include(allowed: false)
      expect(integration.evaluate_relationship(**data, payload: { success: true, events: [] })).to include(allowed: false)
      expect(signals.count).to eq(0)
      route.update(confidence: 0.93)
      expect(client.mutate(synapse_id: route.id, mutation_type: 'route_changed', changes: { routing_strategy: 'round_robin' },
                           trigger: 'manual')).to include(success: false)
      expect(client.handle_pain(synapse_id: route.id)).to include(success: false)
      expect(route.refresh.confidence).to eq(0.93)
      expect(integration.evaluate_relationship(**data)).to include(allowed: true)
      expect(route.refresh.version).to eq(1)
      expect(proposals.count).to be_zero
    end

    it 'requires the fixed collector, evaluation function and untransformed payload on an enabled route' do
      data = measurement(number: 10)
      Legion::Settings.with_overlay(extensions: { synapse: { enabled: false } }) do
        expect(integration.evaluate_relationship(**data)).to include(allowed: false)
      end
      edge = Legion::Data::Model::Relationship[route.relationship_id]
      edge.update(transformation: '{}')
      expect(client.enroll_relationship(relationship_id: edge.id)).to include(reason: :invalid_canary)
      expect(integration.evaluate_relationship(**data)).to include(allowed: false)
      edge.update(transformation: nil)
      Legion::Data::Model::Function[edge.action_id].update(name: 'another')
      expect(integration.evaluate_relationship(**data)).to include(allowed: false)
      expect(signals.count).to be_zero
    end

    it 'leaves malformed grades neutral on delivery, reconciliation and review' do
      score(number: 1, success: true) { |report| report[:score] = 0.0 }
      score(number: 2, success: true) { |report| report[:head_sha] = 'different' }
      score(number: 3, success: false) { |report| report[:evidence_id] = 'unknown' }
      score(number: 4, success: false) { |_, child| child.update(function_args: '{}') }
      score(number: 5, success: true) { |report| report[:status] = 'task.failed' }
      expect(integration.recover_outcomes(limit: 10)).to include(recorded: 0)
      expect(assess).to include(measured: false, checks: [])
      expect(route.refresh.confidence).to eq(0.7)
      expect(client.report(synapse_id: route.id)).to include(neutral_outcomes_24h: 5, unresolved_signals_24h: 0)
    end

    it 'keeps a mixed workflow factual without granting credit or using it to open a challenge' do
      score(number: 1, success: false, origin: 'unverified')
      expect(route.refresh.confidence).to eq(0.7)
      score(number: 2, success: false)
      expect(route.refresh.confidence).to eq(0.65)
      commit_review(job: review, result: assess)
      expect(history[:checks]).to contain_exactly(include(failures: 2, origin_status: 'unverified'))
      expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
      score(number: 3, success: true)
      follow = delivery(route: review_route, status: 'task.queued')
      commit_review(job: follow, result: assess(job: follow))
      expect(history[:recoveries]).to contain_exactly(include(origin_status: 'unverified'))
    end

    it 'holds an older unscreened failure beyond the displayed citations' do
      score(number: 1, success: false, origin: 'unverified')
      score(number: 2, success: false)
      score(number: 3, success: false)
      Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { citation_limit: 1 } } }) do
        commit_review(job: review, result: assess)
        expect(history[:checks]).to contain_exactly(include(failures: 3, origin_status: 'unverified', task_ids: have_attributes(size: 1)))
        expect(client.run_challenge_cycle[:challenged]).to eq(0)
      end
    end

    it 'grades a locally rechecked failure by the stored task result without a second confidence adjustment' do
      2.times { |i| score(number: i + 1, success: false) }
      commit_review(job: review, result: assess)
      expect(client.run_challenge_cycle[:challenged]).to eq(1)
      held = score(number: 3, success: false, origin: :legacy)
      expect(client.run_challenge_cycle[:resolved]).to eq(0)
      previous = route.refresh.confidence
      origin = double('local GitHub reader')
      stub_const('Legion::Extensions::Github::Helpers::TechnicalOrigin', origin)
      allow(origin).to receive(:read).and_return(origin_status: 'screened')
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      expect(verdicts.first.outcome).to eq('correct')
      expect(signals.first(task_id: held.id).downstream_outcome).to eq('unverified')
      recovery = score(number: 4, success: true)
      follow_up = delivery(route: review_route, status: 'task.queued')
      commit_review(job: follow_up, result: assess(job: follow_up))
      expect(history[:recoveries]).to contain_exactly(include(challenge_outcome: 'correct', predicted_outcome: 'failed',
                                                              observed_outcome: 'failed', recovery_id: recovery.id))
      allow(origin).to receive(:read) do |parent_id:, **|
        { origin_status: parent_id == held.parent_id ? 'unverified' : 'screened' }
      end
      expect(history[:recoveries].first).not_to have_key(:observed_outcome)
      expect(client.run_challenge_cycle[:resolved]).to eq(0)
      expect(route.refresh.confidence).to be_within(0.000001).of(previous + 0.02)
    end

    it 'revalidates the origin of a legacy workflow report and every target without manufacturing a grade' do
      2.times { |i| score(number: i + 1, success: false) }
      result = assess
      expect(result[:checks]).to contain_exactly(include(origin_status: 'screened'))
      result[:checks].each { |entry| entry.delete(:origin_status) }
      commit_review(job: review, result: result)
      expect(client.run_challenge_cycle[:challenged]).to eq(1)
      score(number: 3, success: true, origin: 'unverified')
      expect(client.run_challenge_cycle[:resolved]).to eq(0)
      score(number: 4, success: true)
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      expect(client.run_challenge_cycle[:resolved]).to eq(0)
    end

    it 'grades only verified independent changes, and keeps unmeasured executions neutral' do
      score(number: 1, success: false, verified: false)
      expect(route.refresh.confidence).to eq(0.7)
      ids = [score(number: 2, success: false).id, score(number: 3, success: false).id]
      expect(route.refresh.confidence).to eq(0.6)
      commit_review(job: review, result: assess)
      expect(client.run_challenge_cycle).to include(challenged: 1)
      expect(history[:checks]).to contain_exactly(include(task_ids: ids, failures: 2))
      score(number: 4, success: true, verified: false)
      expect(client.run_challenge_cycle).to include(resolved: 0)
      score(number: 5, success: true)
      expect(client.run_challenge_cycle).to include(resolved: 1)
      expect(verdicts.first.outcome).to eq('incorrect')
    end

    it 'never combines or closes a repository failure streak with a different repository' do
      score(number: 1, success: false)
      score(number: 1, success: false, repository: 'Example/other')
      expect(assess[:checks]).to be_empty
      score(number: 2, success: false)
      commit_review(job: review, result: assess)
      expect(client.run_challenge_cycle[:challenged]).to eq(1)
      expect(history[:checks]).to contain_exactly(include(repository: 'Example/widgets', failures: 2))
      score(number: 2, success: false, repository: 'Example/other')
      second = delivery(route: review_route, status: 'task.queued')
      commit_review(job: second, result: assess(job: second))
      expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
      recovery = score(number: 3, success: true, repository: 'Example/other')
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      third = delivery(route: review_route, status: 'task.queued')
      commit_review(job: third, result: assess(job: third))
      expect(history[:checks]).to contain_exactly(include(repository: 'Example/widgets', failures: 2))
      expect(history[:checks].first).not_to have_key(:challenge_outcome)
      expect(history[:recoveries]).to contain_exactly(include(repository: 'Example/other', recovery_id: recovery.id, challenge_outcome: 'incorrect',
                                                              predicted_outcome: 'failed', observed_outcome: 'success'))
      score(number: 3, success: false)
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      expect(verdicts.order(:id).select_map(:outcome)).to eq(%w[correct incorrect])
    end
  end

  it 'distinguishes a completed idle review from no review without exposing another tenant or the saved task contents' do
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true)).to include(reviews: [])
    result = assess
    expect(result).to include(measured: false)
    commit_review(job: review, result: result)
    expect(history).not_to have_key(:reviews)
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: 'false')).not_to have_key(:reviews)
    expect(client.workflow_reviews(tenant_id: 'another', include_reviews: true)).to include(reviews: [])
    first = { task_id: review[:task].id, measured: false, check_count: 0, recovery_count: 0 }
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true)[:reviews]).to eq([first])

    2.times { failure }
    follow_up = delivery(route: review_route, status: 'task.queued')
    commit_review(job: follow_up, result: assess(job: follow_up))
    expect(client.run_challenge_cycle[:challenged]).to eq(1)
    second = { task_id: follow_up[:task].id, measured: true, check_count: 1, recovery_count: 0 }
    summary = client.workflow_reviews(tenant_id: tenant, include_reviews: true)
    expect(summary[:reviews]).to eq([second, first])
    expect(summary[:checks].first).to include(challenge_verdict: 'support')
    expect(history[:checks].first).not_to have_key(:challenge_verdict)
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true, limit: 1)[:reviews]).to eq([second])
    Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { max_checks: 1 } } }) do
      expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true, limit: 9)[:reviews]).to eq([second])
    end
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true, since: Time.now + 60)[:reviews]).to be_empty
    expect(Legion::JSON.dump(summary)).not_to include('unused task input')
    follow_up[:task].update(results: Legion::JSON.dump(result))
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true)[:reviews]).to eq([first])
    review[:parent].update(results: nil)
    expect(client.workflow_reviews(tenant_id: tenant, include_reviews: true)[:reviews]).to be_empty
  end

  it 'requires the registered, correlated ready delivery before reviewing anything' do
    2.times { failure }
    expect(assess(status: 'drafted')).to include(success: false, status: 'task.skipped')
    expect(assess(parent_id: review[:task].id)).to include(success: false, status: 'task.skipped')
    expect(assess(tenant_id: 'another')).to include(success: false, status: 'task.skipped')
    review[:signal].update(passed_attention: false)
    expect(assess).to include(success: false, status: 'task.skipped')
    expect(proposals.count).to eq(0)
    expect(verdicts.count).to eq(0)
  end

  it 'retains the execution-time evidence when a review waits in the queue' do
    pending = review
    2.times { failure }
    result = assess(job: pending)
    expect(result[:checks].size).to eq(1)
    commit_review(job: pending, result: result)
    delivery(route: workflow, status: 'task.completed')
    recorded = client.workflow_reviews(tenant_id: tenant, include_reviews: true)
    expect(recorded[:checks]).to be_empty
    expect(recorded[:reviews]).to eq([{ task_id: pending[:task].id, measured: true, check_count: 1, recovery_count: 0 }])
  end

  it 'requires the original review contract for both scheduled and manual enrollment' do
    edge = Legion::Data::Model::Relationship[review_route.relationship_id]
    source = Legion::Data::Model::Function[edge.trigger_id]
    source.update(remote_invocable: true)
    expect(client.enroll_relationship(relationship_id: edge.id)).to include(success: false, reason: :invalid_review)
    source.update(remote_invocable: false)
    edge.update(conditions: '{')
    expect(client.relationship_status(relationship_id: edge.id)).to include(success: false, reason: :invalid_review)
    copy = Legion::Data::Model::Relationship.create(edge.values.except(:id).merge(relationship_type: 'chain'))
    Legion::Settings.with_overlay(extensions: { synapse: { crystallize: { relationship_ids: [copy.id] } } }) do
      expect(client.crystallize).to include(count: 0)
    end
    expect(client.relationship_status(relationship_id: copy.id)).to include(success: false, reason: :invalid_review)
  end

  it 'requires one exact tenant and never treats a list as a SQL selector' do
    2.times { failure }
    commit_review(job: review, result: assess)
    expect { history(tenant_id: [tenant, 'another']) }.to raise_error(ArgumentError, /tenant_id/)
    input = { parent_id: review[:parent].id, tenant_id: [tenant, 'another'] }
    expect(Legion::Extensions::Synapse::Helpers::WorkflowReview.new.ready?(
             synapse: review_route.values, payload: { status: 'ready' }, review_task: input, evaluation_key: review[:signal].evaluation_key
           )).to be(false)
  end

  it 'admits only newer parents after re-enabling while retaining the completed review and grade' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    delivery(route: workflow, status: 'task.completed')
    client.run_challenge_cycle
    recovered = delivery(route: review_route, status: 'task.queued')
    commit_review(job: recovered, result: assess(job: recovered))
    recorded = history
    expect(recorded[:recoveries]).to contain_exactly(include(challenge_outcome: 'incorrect'))

    edge = Legion::Data::Model::Relationship[review_route.relationship_id]
    expect(client.relationship_status(relationship_id: edge.id)[:after_task_id]).to be_nil
    pending = delivery(route: review_route, status: 'task.queued')
    edge.update(active: false, status: 'inactive')
    older = tasks.create(function_id: edge.trigger_id, tenant_id: tenant, status: 'task.completed', results: pending[:parent].results)
    edge.update(active: true, status: 'active', options: Legion::JSON.dump({ after_task_id: older.id }))
    fresh = Legion::Extensions::Synapse::Client.new
    expect(fresh.relationship_status(relationship_id: edge.id)).to include(success: true, after_task_id: older.id)
    expect(fresh.enroll_relationship(relationship_id: edge.id)).to include(created: false, after_task_id: older.id)
    expect(assess(job: pending)).to include(success: false, status: 'task.skipped')
    key = "task:#{older.id}:relationship:#{edge.id}:child:0"
    decision = Legion::Extensions::Synapse::Integration.evaluate_relationship(
      relationship_id: edge.id, payload: { status: 'ready' }, review_task: { parent_id: older.id, tenant_id: tenant }, evaluation_key: key
    )
    expect(decision).to include(wrapped: true, allowed: false, reason: :unverified_review)
    expect(signals.where(evaluation_key: key).count).to be_zero
    expect(history).to eq(recorded)
    verified = fresh.workflow_reviews(tenant_id: tenant, include_reviews: true)
    expect(verified[:recoveries]).to contain_exactly(include(challenge_outcome: 'incorrect', challenge_verdict: 'support'))
    expect(verified[:reviews].first).to include(task_id: recovered[:task].id, recovery_count: 1, check_count: 0)
    current = delivery(route: review_route, status: 'task.queued')
    expect(assess(job: current)).to include(success: true, measured: true)
  end

  it 'validates only a reserved review cutoff and leaves unrelated workflow options alone' do
    edge = Legion::Data::Model::Relationship[review_route.relationship_id]
    other = Legion::Data::Model::Relationship[workflow.relationship_id]
    other.update(options: Legion::JSON.dump({ after_task_id: 'business data' }))
    expect(client.enroll_relationship(relationship_id: other.id)).to include(success: true, created: false)
    edge.update(options: Legion::JSON.dump({ after_task_id: 0 }))
    expect(client.relationship_status(relationship_id: edge.id)).to include(success: true, after_task_id: 0)
    malformed = [nil, '0', -1, 2.4, true].map { |value| Legion::JSON.dump({ after_task_id: value }) }
    malformed.push('{', '[]', '{}', '{"after_task_id":1,"extra":1}')
    malformed.each do |raw|
      edge.update(options: raw)
      expect(client.relationship_status(relationship_id: edge.id)).to include(success: false, reason: :invalid_review)
    end
  end

  it 'honors a disabled review cycle and the configured proactive proposal limit' do
    2.times { failure }
    commit_review(job: review, result: assess)
    [{ proposals: { max_per_run: 0 } }, { proposals: { proactive: false } }, { workflow_review: { enabled: false } },
     { challenge: { enabled: false } }, { challenge: { outcome_observation_window: 0 } }].each do |policy|
      Legion::Settings.with_overlay(extensions: { synapse: policy }) do
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
      end
    end
    expect(verdicts.count).to eq(0)
    expect(client.run_challenge_cycle).to include(challenged: 1)
  end

  [{ enabled: false }, { workflow_review: { enabled: false } }].each do |policy|
    it "stops admission, measurement and grading on a loaded client with #{policy.inspect}" do
      2.times { failure }
      commit_review(job: review, result: assess)
      pending = delivery(route: review_route, status: 'task.queued')
      parent = tasks.create(function_id: review_route.source_function_id, tenant_id: tenant, status: 'task.completed', results: pending[:parent].results)
      input = { parent_id: parent.id, tenant_id: tenant }
      Legion::Settings.with_overlay(extensions: { synapse: policy }) do
        decision = Legion::Extensions::Synapse::Integration.evaluate_relationship(
          relationship_id: review_route.relationship_id, payload: { status: 'ready' },
          review_task: input, evaluation_key: "task:#{parent.id}:relationship:#{review_route.relationship_id}:child:0"
        )
        expect(decision[:allowed]).to be(false)
        expect(assess(job: pending)).to include(success: false, status: 'task.skipped')
        expect(client.workflow_reviews(tenant_id: tenant)).to include(success: false, checks: [], recoveries: [])
        expect(client.run_challenge_cycle[:challenged]).to eq(0)
      end
      expect(client.run_challenge_cycle[:challenged]).to eq(1)
      delivery(route: workflow, status: 'task.completed')
      Legion::Settings.with_overlay(extensions: { synapse: policy }) do
        expect(client.run_challenge_cycle[:resolved]).to eq(0)
        expect(verdicts.first.outcome).to be_nil
      end
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      expect(verdicts.first.outcome).to eq('incorrect')
    end
  end

  it 'ignores supplied conclusions, unrelated delivery outcomes and repeated attempts to review its own work' do
    other = Array.new(2) { failure(tenant_id: 'another') }
    2.times { delivery(route: review_route, status: 'task.failed') }
    failure
    failure[:signal].update(target_function: 'another')
    failure[:signal].update(target_runner_class: 'Another::Runner')
    failure[:task].update(function_id: review_route.target_function_id)
    failure[:task].update(relationship_id: review_route.relationship_id)
    failure[:parent].update(status: 'task.failed')
    result = assess(checks: [{ failures: 8 }], task_ids: other.map { |row| row[:task].id })
    expect(result).to include(checks: [], recoveries: [])
    expect(proposals.count).to eq(0)
    expect(verdicts.count).to eq(0)
  end

  it 'never proposes a replacement for the review trigger even at autonomous confidence' do
    review_route.update(confidence: 0.95)
    10.times { delivery(route: review_route, status: 'task.failed') }
    transformer = double('transformer')
    expect(transformer).not_to receive(:transform)
    decision = client.evaluate(synapse_id: review_route.id, payload: { status: 'ready' },
                               conditioner_client: double('conditioner', evaluate: { valid: true }), transformer_client: transformer)
    expect(decision).to include(success: true, passed: true)
    expect(client.propose_proactive).to include(proposals: [])
    expect(proposals.count).to eq(0)
  end

  it 'keeps one diagnostic per episode and never installs it as a workflow rule' do
    episodes = Array.new(2) { failure }
    ids = episodes.map { |row| row[:task].id }
    result = assess
    expect(result).to include(success: true, measured: true, recoveries: [])
    expect(result[:checks]).to contain_exactly(include(synapse_id: workflow.id, relationship_id: workflow.relationship_id,
                                                       runner_class: destination, function: 'submit', failures: 2, task_ids: ids))
    assess
    client.run_challenge_cycle
    expect(proposals.count).to eq(0)
    commit_review(job: review, result: result)
    2.times { client.run_challenge_cycle }
    expect(proposals.count).to eq(1)
    expect(verdicts.count).to eq(1)
    proposal = proposals.first
    expect(proposal.values).to include(synapse_id: workflow.id, signal_id: episodes.first[:signal].id, trigger: 'proactive',
                                       proposal_type: 'workflow_review', challenge_state: 'review_only')
    expect(verdicts.first.values).to include(proposal_id: proposal.id, challenger_type: 'workflow', outcome: nil)
    expect(history[:checks].first).to include(proposal_id: proposal.id, challenge_id: verdicts.first.id, predicted_outcome: 'failed')
    expect(history[:checks].first.keys).not_to include(:challenge_outcome, :observed_outcome)
    expect(client.pending_challenges).to be_empty
    expect(client.review_proposal(proposal_id: proposal.id, status: 'applied')).to include(success: false)
    expect(client.review_proposal(proposal_id: proposal.id, status: 'approved')).to include(success: true)
    expect(client.apply_proposal(proposal_id: proposal.id)).to include(success: false)
    expect(workflow.refresh.values).to include(version: 1, transform: nil)
  end

  [nil, { success: true, status: 'drafted' }, { success: false, status: 'ready' }].each do |receipt|
    it "checks the stored Executive receipt when admitting and replaying a review with #{receipt.inspect}" do
      2.times { failure }
      parent = review[:parent]
      ready = parent.results
      changed = Legion::JSON.dump(receipt) if receipt
      parent.update(results: changed)
      expect(assess).to include(success: false, status: 'task.skipped')
      input = { parent_id: parent.id, tenant_id: tenant }
      decision = Legion::Extensions::Synapse::Integration.evaluate_relationship(
        relationship_id: review_route.relationship_id, payload: { status: 'ready' },
        review_task: input, evaluation_key: review[:signal].evaluation_key
      )
      expect(decision[:allowed]).to be(false)
      parent.update(results: ready)
      commit_review(job: review, result: assess)
      expect(history[:checks].size).to eq(1)
      parent.update(results: changed)
      expect(history[:checks]).to be_empty
      expect(client.run_challenge_cycle[:challenged]).to eq(0)
    end
  end

  it 'keeps a later recovery but withholds a grade when the issuing Executive receipt is withdrawn' do
    failures = Array.new(2) { failure[:task].id }
    commit_review(job: review, result: assess)
    expect(client.run_challenge_cycle[:challenged]).to eq(1)
    recovered = delivery(route: workflow, status: 'task.completed')
    expect(client.run_challenge_cycle[:resolved]).to eq(1)
    later = delivery(route: review_route, status: 'task.queued')
    commit_review(job: later, result: assess(job: later))
    vote = verdicts.first.values.dup
    verified = history[:recoveries].first
    expect(verified).to include(task_ids: failures, recovery_id: recovered[:task].id, review_task_id: later[:task].id,
                                challenge_id: vote[:id], challenge_outcome: 'incorrect')

    receipt = review[:parent].results
    review[:parent].update(results: Legion::JSON.dump({ success: true, status: 'drafted' }))
    current = client.workflow_reviews(tenant_id: tenant, include_reviews: true)
    expect(current[:recoveries]).to eq([verified.except(:proposal_id, :challenge_id, :challenge_outcome, :predicted_outcome, :observed_outcome)])
    expect(current[:reviews].map { |row| row[:task_id] }).to eq([later[:task].id])
    expect(verdicts.naked.all).to eq([vote])

    review[:parent].update(results: receipt)
    expect(history[:recoveries]).to eq([verified])
    expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
    expect(verdicts.naked.all).to eq([vote])
  end

  it 'keeps the original prediction reserved without attributing it to a later review after cancellation' do
    2.times { failure }
    commit_review(job: review, result: assess)
    expect(client.run_challenge_cycle[:challenged]).to eq(1)
    later = delivery(route: review_route, status: 'task.queued')
    commit_review(job: later, result: assess(job: later))
    review[:task].update(cancelled_at: Time.now)
    expect(history[:checks].first.keys).not_to include(:challenge_id, :proposal_id, :challenge_outcome)
    expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
    expect(verdicts.select_map(:outcome)).to eq([nil])
  end

  it 'rejects a changed child index on the single ready transition' do
    2.times { failure }
    commit_review(job: review, result: assess)
    review[:signal].update(evaluation_key: "task:#{review[:parent].id}:relationship:#{review_route.relationship_id}:child:9")
    expect(history[:checks]).to be_empty
    expect(client.run_challenge_cycle[:challenged]).to eq(0)
    expect(verdicts.count).to eq(0)
  end

  it 'does not issue a prediction for an earlier version of the reviewed route' do
    2.times { failure }
    commit_review(job: review, result: assess)
    change = client.mutate(synapse_id: workflow.id, mutation_type: 'route_changed', changes: { routing_strategy: 'round_robin' }, trigger: 'manual')
    expect(change).to include(success: true, version: 2)
    expect(client.run_challenge_cycle[:challenged]).to eq(0)
    expect(proposals.count).to eq(0)
  end

  it 'does not assign an old failure streak to a newly reviewed version of a route' do
    2.times { failure }
    change = client.mutate(synapse_id: workflow.id, mutation_type: 'route_changed', changes: { routing_strategy: 'round_robin' }, trigger: 'manual')
    expect(change).to include(success: true, version: 2)
    expect(assess).to include(measured: false, checks: [])
    2.times { failure[:signal].update(created_at: Time.now) }
    expect(assess[:checks]).to contain_exactly(include(version: 2, failures: 2))
  end

  it 'does not grade a prediction after a cited delivery no longer belongs to the same tenant' do
    cited = failure
    failure
    commit_review(job: review, result: assess)
    expect(client.run_challenge_cycle[:challenged]).to eq(1)
    cited[:task].update(tenant_id: 'another')
    delivery(route: workflow, status: 'task.completed')
    expect(client.run_challenge_cycle[:resolved]).to eq(0)
    expect(verdicts.first.outcome).to be_nil
  end

  it 'keeps one prediction as history slides until a successful delivery separates the failure streaks' do
    Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { history_limit: 2, min_failures: 2 } } }) do
      2.times { failure }
      commit_review(job: review, result: assess)
      expect(client.run_challenge_cycle[:challenged]).to eq(1)

      failure
      repeated = delivery(route: review_route, status: 'task.queued')
      commit_review(job: repeated, result: assess(job: repeated))
      expect(client.run_challenge_cycle).to include(resolved: 1, challenged: 0)
      expect(verdicts.count).to eq(1)

      delivery(route: workflow, status: 'task.completed')
      2.times { failure }
      restarted = delivery(route: review_route, status: 'task.queued')
      commit_review(job: restarted, result: assess(job: restarted))
      expect(client.run_challenge_cycle[:challenged]).to eq(1)
      expect(verdicts.count).to eq(2)
    end
  end

  { 'task.completed' => 'incorrect', 'task.failed' => 'correct', 'task.exception' => 'correct' }.each do |status, grade|
    it "grades the prediction once from a later independent #{status} task on that route" do
      2.times { failure }
      commit_review(job: review, result: assess)
      client.run_challenge_cycle
      verdict = verdicts.first
      failure(tenant_id: 'another')
      delivery(route: review_route, status: 'task.completed')
      client.run_challenge_cycle
      expect(verdict.refresh.outcome).to be_nil

      answer = delivery(route: workflow, status: status)
      observed = answer[:signal].downstream_outcome
      client.run_challenge_cycle
      expect(verdict.refresh.outcome).to eq(grade)
      expect(verdict.resolved_at).not_to be_nil
      original = verdict.values.dup
      later = delivery(route: workflow, status: 'task.completed')
      follow_up = delivery(route: review_route, status: 'task.queued')
      commit_review(job: follow_up, result: assess(job: follow_up))
      client.run_challenge_cycle
      recovery = status == 'task.completed' ? answer : later
      expected = { challenge_id: verdict.id, challenge_outcome: grade, predicted_outcome: 'failed', observed_outcome: observed,
                   recovery_id: recovery[:task].id }
      expect(history[:recoveries]).to contain_exactly(include(expected))
      detail = client.workflow_reviews(tenant_id: tenant, include_reviews: true)[:recoveries].first
      expect(detail).to include(**expected, challenge_verdict: 'support')
      expect(detail.keys).not_to include(:observation, :tenant_id, :parent_id, :signal_id, :task_id, :reasoning, :score)
      failure
      client.run_challenge_cycle
      expect(verdict.refresh.values).to eq(original)
      expect(proposals.count).to eq(1)
      expect(verdicts.count).to eq(1)
    end
  end

  it 'does not count a late signal on an already known task or a new child of a known parent' do
    2.times { failure }
    commit_review(job: review, result: assess)
    known = tasks.create(function_id: workflow.source_function_id, status: 'task.completed', tenant_id: tenant)
    child = tasks.create(parent_id: known.id, master_id: known.id, function_id: workflow.target_function_id,
                         relationship_id: workflow.relationship_id, status: 'task.failed', tenant_id: tenant)
    expect(client.run_challenge_cycle[:challenged]).to eq(1)
    [child, tasks.create(child.values.except(:id))].each_with_index do |task, index|
      signals.create(synapse_id: workflow.id, task_id: task.id, target_runner_class: destination, target_function: 'submit',
                     passed_attention: true, transform_success: true, downstream_outcome: 'failed',
                     evaluation_key: "task:#{known.id}:relationship:#{workflow.relationship_id}:child:#{index}")
      expect(client.run_challenge_cycle[:resolved]).to eq(0)
    end
    delivery(route: workflow, status: 'task.completed')
    expect(client.run_challenge_cycle[:resolved]).to eq(1)
    expect(verdicts.first.outcome).to eq('incorrect')
  end

  it 'does not infer a result from a recovery that has yet to grade a forecast' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    delivery(route: workflow, status: 'task.completed')
    later = delivery(route: review_route, status: 'task.queued')
    commit_review(job: later, result: assess(job: later))
    entry = history[:recoveries].first
    expect(entry).to include(challenge_id: verdicts.first.id, predicted_outcome: 'failed')
    expect(entry.keys).not_to include(:observed_outcome, :challenge_outcome)
    expect(verdicts.first.outcome).to be_nil
  end

  context 'when late children establish another failure streak before the first independent answer' do
    def parent_task
      tasks.create(function_id: workflow.source_function_id, status: 'task.completed', tenant_id: tenant)
    end

    def overlap
      2.times { failure }
      older = Array.new(3) { parent_task }
      commit_review(job: review, result: assess)
      expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
      between = parent_task
      delivery(route: workflow, status: 'task.completed', parent: older.shift)
      older.each { |parent| delivery(route: workflow, status: 'task.failed', parent: parent) }
      later = delivery(route: review_route, status: 'task.queued')
      commit_review(job: later, result: assess(job: later))
      expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
      between
    end

    it 'gives a shared future delivery to the later question only and never counts it twice after restart' do
      overlap
      answer = delivery(route: workflow, status: 'task.completed')
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      expect(verdicts.order(:id).select_map(:outcome)).to eq([nil, 'incorrect'])
      expect(proposals.order(:id).select_map(:status)).to eq(%w[expired challenged])
      expect(client.challenger_stats).to include(total: 1, correct: 0, by_type: { 'workflow' => 1 })
      follow_up = delivery(route: review_route, status: 'task.queued')
      commit_review(job: follow_up, result: assess(job: follow_up))
      expect(history[:recoveries]).to contain_exactly(include(challenge_id: verdicts.order(:id).last.id, observed_outcome: 'success',
                                                              recovery_id: answer[:task].id))
      delivery(route: workflow, status: 'task.completed')
      expect(Legion::Extensions::Synapse::Client.new.run_challenge_cycle).to include(challenged: 0, resolved: 0)
      expect(verdicts.order(:id).select_map(:outcome)).to eq([nil, 'incorrect'])
    end

    it 'preserves a separate earlier answer when only the first question can use its parent' do
      between = overlap
      first = delivery(route: workflow, status: 'task.failed', parent: between)
      second = delivery(route: workflow, status: 'task.completed')
      expect(client.run_challenge_cycle[:resolved]).to eq(2)
      expect(verdicts.order(:id).select_map(:outcome)).to eq(%w[correct incorrect])
      recorded = proposals.order(:id).select_map(:output).map { |value| Legion::JSON.load(value).dig(:observation, :task_id) }
      expect(recorded).to eq([first[:task].id, second[:task].id])
    end

    it 'withholds both grades while the later question has an unreadable boundary' do
      overlap
      delivery(route: workflow, status: 'task.completed')
      latest = proposals.order(:id).last
      original = latest.inputs
      ['{', '{}', Legion::JSON.dump(Legion::JSON.load(original).merge(after_task_id: 0))].each do |invalid|
        latest.update(inputs: invalid)
        expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
        expect(proposals.select_map(:status)).to eq(%w[pending pending])
      end
      latest.update(inputs: original)
      expect(client.run_challenge_cycle[:resolved]).to eq(1)
      expect(verdicts.order(:id).select_map(:outcome)).to eq([nil, 'incorrect'])
    end

    it 'keeps independent questions on the same relationship separate across tenants' do
      [tenant, 'other'].each do |scope|
        2.times { failure(tenant_id: scope) }
        issuing = delivery(route: review_route, status: 'task.queued', tenant_id: scope)
        commit_review(job: issuing, result: assess(job: issuing))
        expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)
      end
      delivery(route: workflow, status: 'task.completed')
      failure(tenant_id: 'other')
      expect(client.run_challenge_cycle[:resolved]).to eq(2)
      expect(verdicts.order(:id).select_map(:outcome)).to eq(%w[incorrect correct])
    end
  end

  it 'keeps a recorded grade but never substitutes another matching failure when the graded delivery is withdrawn' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    answer = failure
    expect(client.run_challenge_cycle[:resolved]).to eq(1)
    answer[:task].update(cancelled_at: Time.now)
    failure
    later = delivery(route: review_route, status: 'task.queued')
    commit_review(job: later, result: assess(job: later))
    entry = history[:checks].first
    expect(entry).to include(predicted_outcome: 'failed', challenge_outcome: 'correct')
    expect(entry).not_to have_key(:observed_outcome)
    expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
  end

  it 'requires the exact recorded task and a verified delivery for a historical forecast without a structured observation' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    proposal = proposals.first
    original = proposal.output
    legacy = Legion::JSON.load(proposal.inputs).except(:after_task_id)
    proposal.update(inputs: Legion::JSON.dump(legacy))
    answer = failure
    expect(client.run_challenge_cycle[:resolved]).to eq(1)
    proposal.refresh.update(output: original)
    later = delivery(route: review_route, status: 'task.queued')
    commit_review(job: later, result: assess(job: later))
    vote = verdicts.first
    vote.update(reasoning: "Predicted failure. Task #{answer[:task].id} reported failed.")
    expect(history[:checks]).to contain_exactly(include(challenge_outcome: 'correct', predicted_outcome: 'failed', observed_outcome: 'failed'))
    vote.update(reasoning: 'Predicted failure. Task 999 reported failed.')
    expect(history[:checks].first).not_to have_key(:observed_outcome)
    expect(verdicts.first.reasoning).to eq(vote.reasoning)
  end

  it 'does not grade a missing or changed question, an unrelated vote, or an ambiguous workflow challenge' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    proposal = proposals.first
    vote = verdicts.first
    original = proposal.output
    inputs = proposal.inputs
    [nil, '{', '[]', '{}'].each do |wrong|
      proposal.update(inputs: wrong)
      expect(client.run_challenge_cycle).to include(challenged: 0, resolved: 0)
      expect(history[:checks].first.keys).not_to include(:challenge_id, :observed_outcome)
    end
    proposal.update(inputs: inputs)
    delivery(route: workflow, status: 'task.completed')
    [nil, '{', '[]', '{}', Legion::JSON.dump({ action: 'verify_next_delivery', prediction: 'success' })].each do |wrong|
      proposal.update(output: wrong)
      expect(client.run_challenge_cycle[:resolved]).to eq(0)
    end
    proposal.update(output: original)
    vote.update(verdict: 'abstain')
    expect(client.run_challenge_cycle[:resolved]).to eq(0)
    vote.update(verdict: 'support')
    verdicts.create(vote.values.except(:id))
    expect(client.run_challenge_cycle[:resolved]).to eq(0)
    expect(verdicts.select_map(:outcome)).to eq([nil, nil])
    expect(proposal.refresh.status).to eq('pending')
  end
  it 'continues beyond a full page of invalid forecast candidates' do
    Legion::Settings.with_overlay(extensions: { synapse: { workflow_review: { history_limit: 2, min_failures: 2 } } }) do
      2.times { failure }
      commit_review(job: review, result: assess)
      expect(client.run_challenge_cycle).to include(challenged: 1, resolved: 0)

      2.times do
        held = delivery(route: workflow, status: 'task.completed')
        held[:signal].update(evaluation_key: nil)
      end
      eligible = delivery(route: workflow, status: 'task.completed')

      expect(client.run_challenge_cycle).to include(resolved: 1)
      expect(eligible[:signal].refresh.downstream_outcome).to eq('success')
    end
  end

  it 'leaves deliveries arriving during a forecast scan for the next pass' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    held = delivery(route: workflow, status: 'task.completed')
    held[:signal].update(evaluation_key: nil)
    inspector = Legion::Extensions::Synapse::Helpers::WorkflowReview.new
    arrived = nil
    allow(inspector).to receive(:valid_key?).and_wrap_original do |method, row:|
      if row[:signal_id] == held[:signal].id && arrived.nil?
        arrived = delivery(route: workflow, status: 'task.completed')
        arrived[:signal].update(created_at: held[:signal].created_at)
      end
      method.call(row: row)
    end
    forecast = Legion::Extensions::Synapse::Helpers::WorkflowForecast.new(review: inspector, proposal: proposals.first.values)

    expect(forecast.resolve).to be_falsey
    expect(arrived).not_to be_nil
    expect(verdicts.first.outcome).to be_nil
    expect(forecast.resolve).to be(true)
    expect(verdicts.first.outcome).to eq('incorrect')
  end

  it 'rolls back both the receipt and grade if delivery is withdrawn while the challenge is being claimed' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    answer = failure
    proposal = proposals.first
    original = proposal.values.dup
    inspector = Legion::Extensions::Synapse::Helpers::WorkflowReview.new
    allow(inspector).to receive(:valid_key?).and_wrap_original do |method, row:|
      answer[:task].update(cancelled_at: Time.now) if row[:task_id] == answer[:task].id
      method.call(row: row)
    end
    forecast = Legion::Extensions::Synapse::Helpers::WorkflowForecast.new(review: inspector, proposal: proposal.values)
    expect(forecast.resolve).to be_falsey
    expect(proposal.refresh.values).to eq(original)
    expect(verdicts.first.outcome).to be_nil
    delivery(route: workflow, status: 'task.completed')
    expect(client.run_challenge_cycle[:resolved]).to eq(1)
    expect(verdicts.first.outcome).to eq('incorrect')
  end

  it 'requires the stored observation, vote and exact signal to agree before publishing an outcome' do
    2.times { failure }
    commit_review(job: review, result: assess)
    client.run_challenge_cycle
    answer = failure
    client.run_challenge_cycle
    extra = failure
    later = delivery(route: review_route, status: 'task.queued')
    commit_review(job: later, result: assess(job: later))
    proposal = proposals.first
    vote = verdicts.first
    output = Legion::JSON.load(proposal.output)
    receipt = output.fetch(:observation)
    expect(receipt).to include(signal_id: answer[:signal].id, task_id: answer[:task].id, parent_id: answer[:parent].id,
                               challenge_id: vote.id, outcome: 'failed')
    replacement = receipt.merge(signal_id: extra[:signal].id, task_id: extra[:task].id, parent_id: extra[:parent].id)
    [nil, [], {}, receipt.merge(signal_id: [answer[:signal].id]), receipt.merge(challenge_id: vote.id + 1),
     receipt.merge(outcome: 'success'), replacement].each do |changed|
      proposal.update(output: Legion::JSON.dump(output.merge(observation: changed)))
      expect(history[:checks].first).not_to have_key(:observed_outcome)
    end
    proposal.update(output: Legion::JSON.dump(output))
    vote.update(outcome: 'incorrect')
    expect(history[:checks].first).not_to have_key(:observed_outcome)
    vote.update(outcome: 'correct')
    expect(history[:checks].first).to include(observed_outcome: 'failed')
    proposal.update(output: nil)
    expect(history[:checks].first.keys).not_to include(:predicted_outcome, :observed_outcome)
  end

  it 'reads only completed reviews after a fresh client and closes the episode on an independent success' do
    ids = Array.new(2) { failure[:task].id }
    result = assess
    expect(history).to include(checks: [], recoveries: [])
    commit_review(job: review, result: result)
    expect(history[:checks]).to contain_exactly(include(task_ids: ids, review_task_id: review[:task].id))
    expect(history(tenant_id: 'another')).to include(checks: [], recoveries: [])
    expect(history(tenant_id: nil)).to include(checks: [], recoveries: [])
    expect(Legion::JSON.dump(history)).not_to include('unused task input')

    success = delivery(route: workflow, status: 'task.completed')
    follow_up = delivery(route: review_route, status: 'task.queued')
    recovery = assess(job: follow_up)
    expect(recovery[:checks]).to be_empty
    expect(recovery[:recoveries]).to contain_exactly(include(task_ids: ids, recovery_id: success[:task].id))
    commit_review(job: follow_up, result: recovery)
    expect(history[:recoveries]).to contain_exactly(include(recovery_id: success[:task].id))
  end
end
