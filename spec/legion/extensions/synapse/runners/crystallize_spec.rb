# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/runners/crystallize'

RSpec.describe Legion::Extensions::Synapse::Runners::Crystallize do
  subject(:crystallizer) { Legion::Extensions::Synapse::Client.new }

  after do
    Legion::Extensions::Synapse::Data::Model::Synapse.where(origin: 'emergent').delete
  end

  it 'honors an explicit false crystallize setting without recovery, enrollment or emergent writes' do
    pairs = [{ source_function_id: 700, target_function_id: 701, count: 20 }]

    Legion::Settings.with_overlay(extensions: { synapse: { crystallize: { enabled: false } } }) do
      expect(crystallizer.crystallize(signal_pairs: pairs)).to eq(success: true, created: [], count: 0)
    end

    expect(Legion::Extensions::Synapse::Data::Model::Synapse.where(source_function_id: 700, target_function_id: 701).count).to be_zero
  end

  describe 'explicit relationship enrollment' do
    let(:ids) { [11, 11, 12, 13, 14] }

    around do |example|
      Legion::Settings.with_overlay(extensions: { synapse: { crystallize: { relationship_ids: ids } } }) { example.run }
    end

    before do
      DB.create_table(:extensions) do
        primary_key :id
        TrueClass :active, default: true
        String :name
      end
      DB.create_table(:runners) do
        primary_key :id
        TrueClass :active, default: true
        Integer :extension_id
        String :namespace
      end
      DB.create_table(:functions) do
        primary_key :id
        TrueClass :active, default: true
        TrueClass :remote_invocable, default: true
        Integer :runner_id, default: 1
        String :name
      end
      DB.create_table(:synapse_test_relationships) do
        primary_key :id
        TrueClass :active, default: true
        Integer :trigger_id
        Integer :action_id
        String :transformation
        String :engine
      end
      stub_const('Legion::Data::Model::Relationship', Class.new(Sequel::Model) { set_dataset :synapse_test_relationships })
      stub_const('Legion::Data::Model::Extension', Class.new(Sequel::Model) { set_dataset :extensions })
      stub_const('Legion::Data::Model::Runner', Class.new(Sequel::Model) { set_dataset :runners })
      stub_const('Legion::Data::Model::Function', Class.new(Sequel::Model) { set_dataset :functions })
      Legion::Data::Model::Extension.insert(id: 1, name: 'example')
      Legion::Data::Model::Runner.insert(id: 1, namespace: 'Example::Runners::Jobs', extension_id: 1)
      Legion::Data::Model::Function.insert(id: 1)
      Legion::Data::Model::Function.insert(id: 2)
      Legion::Data::Model::Function.insert(id: 3, remote_invocable: false)
      Legion::Data::Model::Relationship.insert(id: 11, trigger_id: 1, action_id: 2, transformation: '$.results', engine: 'jsonpath')
      Legion::Data::Model::Relationship.insert(id: 12, trigger_id: 1, action_id: 2, active: false)
      Legion::Data::Model::Relationship.insert(id: 13, trigger_id: 1, action_id: 3)
      Legion::Data::Model::Relationship.insert(id: 15, trigger_id: 1, action_id: 2)
    end

    after do
      Legion::Extensions::Synapse::Data::Model::Synapse.where(relationship_id: 11).delete
      DB.drop_table(:synapse_test_relationships, :functions, :runners, :extensions)
    end

    it 'opts in only configured live relationships and keeps learned state across cycles' do
      result = crystallizer.crystallize
      expect(result[:count]).to eq(1)
      route = Legion::Extensions::Synapse::Data::Model::Synapse[result[:created].first.fetch(:id)]
      expect(route.values).to include(relationship_id: 11, origin: 'explicit', source_function_id: 1, target_function_id: 2)
      expect(Legion::JSON.load(route.transform)).to include(engine: 'jsonpath', template: '$.results')
      route.update(confidence: 0.9, status: 'dampened')
      expect(crystallizer.crystallize[:count]).to eq(0)
      expect(route.refresh.values).to include(confidence: 0.9, status: 'dampened')
    end

    it 'does not alter routing for a supplied sample' do
      expect(crystallizer.crystallize(signal_pairs: [])[:count]).to eq(0)
    end

    it 'checks the selected relationship without writing and enrolls it once even after a restart' do
      expect(crystallizer.relationship_status(relationship_id: 11)).to include(success: true, enrolled: false, synapse_id: nil)
      created = crystallizer.enroll_relationship(relationship_id: 11)
      expect(created).to include(created: true, enrolled: true, source_function_id: 1, target_function_id: 2)
      route = Legion::Extensions::Synapse::Data::Model::Synapse[created[:synapse_id]]
      route.update(confidence: 0.86)
      fresh = Legion::Extensions::Synapse::Client.new
      expect(fresh.enroll_relationship(relationship_id: 11)).to include(created: false, synapse_id: route.id)
      expect(route.refresh.confidence).to eq(0.86)
      expect(fresh.relationship_status(relationship_id: 15)).to include(enrolled: false)
      Legion::Data::Model::Relationship[11].update(active: false)
      expect(fresh.enroll_relationship(relationship_id: 11)).to include(success: false, reason: :disabled)
      expect(fresh.relationship_status(relationship_id: 11, include_disabled: true)).to include(success: true, enrolled: true)
    end

    it 'rejects missing, inactive or local destinations and never changes a conflicting route' do
      expect(crystallizer.enroll_relationship(relationship_id: '*')).to include(success: false, reason: :invalid_id)
      expect(crystallizer.enroll_relationship(relationship_id: 14)).to include(success: false, reason: :missing)
      expect(crystallizer.enroll_relationship(relationship_id: 13)).to include(success: false, reason: :unavailable)
      Legion::Data::Model::Function[1].update(remote_invocable: false)
      created = crystallizer.enroll_relationship(relationship_id: 11)
      expect(created).to include(success: true)
      route = Legion::Extensions::Synapse::Data::Model::Synapse[created[:synapse_id]]
      route.update(status: 'dampened')
      expect(crystallizer.enroll_relationship(relationship_id: 11)).to include(success: false, reason: :conflicting_route)
      expect(route.refresh.status).to eq('dampened')
      Legion::Data::Model::Runner[1].update(active: false)
      expect(crystallizer.enroll_relationship(relationship_id: 11)).to include(success: false, reason: :unavailable)
      Legion::Data::Model::Runner[1].update(active: true)
      Legion::Data::Model::Extension[1].update(active: false)
      expect(crystallizer.enroll_relationship(relationship_id: 11)).to include(success: false, reason: :unavailable)
    end

    it 'rejects an invalid selector before creating any relationships' do
      ids << '*'
      expect { crystallizer.crystallize }.to raise_error(ArgumentError, /relationship_ids/)
    end
  end

  describe 'scheduled traffic discovery' do
    before do
      DB.create_table(:tasks) do
        primary_key :id
        Integer :parent_id
        Integer :function_id
        String :status
      end
      require 'legion/data/models/task'
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[task])
      parent = Legion::Data::Model::Task.create(function_id: 900, status: 'task.completed')
      20.times { Legion::Data::Model::Task.create(parent_id: parent.id, function_id: 901, status: 'task.completed') }
    end

    after { DB.drop_table(:tasks) }

    it 'creates an observing synapse without caller supplied pairs and does not duplicate it' do
      expect(crystallizer.crystallize[:count]).to eq(1)
      synapse = Legion::Extensions::Synapse::Data::Model::Synapse.first(source_function_id: 900, target_function_id: 901)
      expect(synapse.status).to eq('observing')
      expect(crystallizer.crystallize[:count]).to eq(0)
    end

    it 'ignores incomplete tasks and below threshold traffic' do
      Legion::Data::Model::Task.first(function_id: 901).update(status: 'task.failed')
      expect(crystallizer.crystallize[:count]).to eq(0)
    end

    it 'skips the host query when sampling is disabled' do
      Legion::Settings.with_overlay(extensions: { synapse: { crystallize: { traffic_sample_limit: 0 } } }) do
        expect(Legion::Data::Model::Task).not_to receive(:where)
        expect(crystallizer.crystallize[:count]).to eq(0)
      end
    end

    it 'bounds collection to the latest completed children' do
      Legion::Settings.with_overlay(extensions: { synapse: { crystallize: { traffic_sample_limit: 19 } } }) do
        expect(crystallizer.crystallize[:count]).to eq(0)
        expect(crystallizer.crystallize(threshold: 19)[:count]).to eq(1)
      end
    end
  end

  describe '#crystallize' do
    it 'does not require host task history for standalone clients' do
      expect(crystallizer.crystallize).to eq(success: true, created: [], count: 0)
    end

    context 'with empty input' do
      it 'returns success with zero count' do
        result = crystallizer.crystallize(signal_pairs: [])
        expect(result[:success]).to be true
        expect(result[:count]).to eq(0)
        expect(result[:created]).to be_empty
      end
    end

    context 'with pairs below threshold' do
      let(:pairs) { [{ source_function_id: 101, target_function_id: 202, count: 5 }] }

      it 'skips pairs below threshold' do
        result = crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        expect(result[:count]).to eq(0)
      end
    end

    context 'with pairs meeting threshold' do
      let(:pairs) { [{ source_function_id: 201, target_function_id: 301, count: 25 }] }

      after do
        Legion::Extensions::Synapse::Data::Model::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).delete
      end

      it 'creates emergent synapse' do
        result = crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        expect(result[:count]).to eq(1)
        expect(result[:created].first[:source]).to eq(201)
        expect(result[:created].first[:target]).to eq(301)
      end

      it 'sets origin to emergent' do
        crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        synapse = Legion::Extensions::Synapse::Data::Model::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).first
        expect(synapse.origin).to eq('emergent')
      end

      it 'sets status to observing' do
        crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        synapse = Legion::Extensions::Synapse::Data::Model::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).first
        expect(synapse.status).to eq('observing')
      end

      it 'sets confidence to 0.3 (emergent starting score)' do
        crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        synapse = Legion::Extensions::Synapse::Data::Model::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).first
        expect(synapse.confidence).to eq(0.3)
      end
    end

    context 'when synapse already exists' do
      let(:pairs) { [{ source_function_id: 401, target_function_id: 501, count: 30 }] }

      let!(:existing) do
        Legion::Extensions::Synapse::Data::Model::Synapse.create(
          source_function_id:  401,
          target_function_id:  501,
          routing_strategy:    'direct',
          confidence:          0.5,
          baseline_throughput: 0.0,
          origin:              'explicit',
          status:              'active',
          version:             1
        )
      end

      after { existing.delete }

      it 'skips duplicate synapses' do
        result = crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        expect(result[:count]).to eq(0)
      end
    end

    context 'with multiple pairs' do
      let(:pairs) do
        [
          { source_function_id: 601, target_function_id: 701, count: 25 },
          { source_function_id: 602, target_function_id: 702, count: 5 },
          { source_function_id: 603, target_function_id: 703, count: 30 }
        ]
      end

      after do
        Legion::Extensions::Synapse::Data::Model::Synapse.where(
          source_function_id: [601, 603]
        ).delete
      end

      it 'creates only pairs that meet threshold' do
        result = crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        expect(result[:count]).to eq(2)
      end
    end
  end
end
