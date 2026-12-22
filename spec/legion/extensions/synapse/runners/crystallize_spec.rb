# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/runners/crystallize'

RSpec.describe Legion::Extensions::Synapse::Runners::Crystallize do
  subject(:crystallizer) { Legion::Extensions::Synapse::Client.new }

  after do
    Legion::Data::Model::Synapse::Synapse.where(origin: 'emergent').delete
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
      synapse = Legion::Data::Model::Synapse::Synapse.first(source_function_id: 900, target_function_id: 901)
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
        Legion::Data::Model::Synapse::Synapse.where(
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
        synapse = Legion::Data::Model::Synapse::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).first
        expect(synapse.origin).to eq('emergent')
      end

      it 'sets status to observing' do
        crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        synapse = Legion::Data::Model::Synapse::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).first
        expect(synapse.status).to eq('observing')
      end

      it 'sets confidence to 0.3 (emergent starting score)' do
        crystallizer.crystallize(signal_pairs: pairs, threshold: 20)
        synapse = Legion::Data::Model::Synapse::Synapse.where(
          source_function_id: 201, target_function_id: 301
        ).first
        expect(synapse.confidence).to eq(0.3)
      end
    end

    context 'when synapse already exists' do
      let(:pairs) { [{ source_function_id: 401, target_function_id: 501, count: 30 }] }

      let!(:existing) do
        Legion::Data::Model::Synapse::Synapse.create(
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
        Legion::Data::Model::Synapse::Synapse.where(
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
