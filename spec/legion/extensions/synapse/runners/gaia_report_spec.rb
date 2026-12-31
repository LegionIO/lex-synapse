# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/runners/gaia_report'

RSpec.describe Legion::Extensions::Synapse::Runners::GaiaReport do
  subject(:reporter) { Legion::Extensions::Synapse::Client.new }

  def make_synapse(status: 'active', confidence: 0.7, origin: 'explicit')
    Legion::Extensions::Synapse::Data::Model::Synapse.create(
      routing_strategy:    'direct',
      confidence:          confidence,
      baseline_throughput: 1.0,
      origin:              origin,
      status:              status,
      version:             1
    )
  end

  after(:each) do
    Legion::Extensions::Synapse::Data::Model::SynapseSignal.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseProposal.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::SynapseMutation.each(&:delete)
    Legion::Extensions::Synapse::Data::Model::Synapse.each(&:delete)
  end

  describe '#gaia_summary' do
    context 'with no synapses' do
      it 'returns success true' do
        result = reporter.gaia_summary
        expect(result[:success]).to be true
      end

      it 'returns zero counts' do
        result = reporter.gaia_summary
        expect(result[:total_synapses]).to eq(0)
        expect(result[:active_count]).to eq(0)
        expect(result[:dampened_count]).to eq(0)
        expect(result[:observing_count]).to eq(0)
      end

      it 'returns zero avg_confidence' do
        result = reporter.gaia_summary
        expect(result[:avg_confidence]).to eq(0.0)
      end

      it 'returns zero elevated_pain_count' do
        result = reporter.gaia_summary
        expect(result[:elevated_pain_count]).to eq(0)
      end

      it 'returns health_score of 1.0 when no synapses' do
        result = reporter.gaia_summary
        expect(result[:health_score]).to eq(1.0)
      end
    end

    context 'with mixed status synapses' do
      before do
        make_synapse(status: 'active', confidence: 0.8)
        make_synapse(status: 'active', confidence: 0.6)
        make_synapse(status: 'dampened', confidence: 0.4)
        make_synapse(status: 'observing', confidence: 0.3)
      end

      it 'returns correct total_synapses count' do
        result = reporter.gaia_summary
        expect(result[:total_synapses]).to eq(4)
      end

      it 'returns correct active_count' do
        result = reporter.gaia_summary
        expect(result[:active_count]).to eq(2)
      end

      it 'returns correct dampened_count' do
        result = reporter.gaia_summary
        expect(result[:dampened_count]).to eq(1)
      end

      it 'returns correct observing_count' do
        result = reporter.gaia_summary
        expect(result[:observing_count]).to eq(1)
      end

      it 'returns emergent_candidates equal to observing_count' do
        result = reporter.gaia_summary
        expect(result[:emergent_candidates]).to eq(1)
      end

      it 'calculates avg_confidence over active synapses only' do
        result = reporter.gaia_summary
        expect(result[:avg_confidence]).to eq(0.7)
      end
    end

    context 'elevated pain detection' do
      before do
        make_synapse(status: 'active', confidence: 0.2)
        make_synapse(status: 'active', confidence: 0.8)
      end

      it 'counts active synapses with confidence < 0.3 as elevated pain' do
        result = reporter.gaia_summary
        expect(result[:elevated_pain_count]).to eq(1)
      end
    end

    context 'health_score computation' do
      before do
        make_synapse(status: 'active', confidence: 0.8)
        make_synapse(status: 'active', confidence: 0.8)
        make_synapse(status: 'dampened', confidence: 0.4)
      end

      it 'computes health_score as healthy_active / (active + dampened)' do
        result = reporter.gaia_summary
        # 2 active, 0 elevated pain, 1 dampened => 2/3
        expect(result[:health_score]).to eq(0.6667)
      end
    end

    context 'health_score with all active synapses in pain' do
      before do
        make_synapse(status: 'active', confidence: 0.1)
        make_synapse(status: 'active', confidence: 0.2)
      end

      it 'clamps health_score to 0.0' do
        result = reporter.gaia_summary
        expect(result[:health_score]).to eq(0.0)
      end
    end
  end

  describe '#gaia_summary blast_distribution' do
    context 'with no synapses' do
      it 'returns blast_distribution with all zeros' do
        result = reporter.gaia_summary
        expect(result[:blast_distribution]).to eq('LOW' => 0, 'MED' => 0, 'HIGH' => 0, 'CRITICAL' => 0, 'unknown' => 0)
      end
    end

    context 'with synapses of various blast_radius tiers' do
      before do
        make_synapse(status: 'active', confidence: 0.8).tap { |s| s.update(blast_radius: 'LOW') }
        make_synapse(status: 'active', confidence: 0.7).tap { |s| s.update(blast_radius: 'MED') }
        make_synapse(status: 'active', confidence: 0.6).tap { |s| s.update(blast_radius: 'HIGH') }
        make_synapse(status: 'active', confidence: 0.5).tap { |s| s.update(blast_radius: 'CRITICAL') }
        make_synapse(status: 'active', confidence: 0.4)
      end

      it 'counts each tier correctly' do
        result = reporter.gaia_summary
        dist = result[:blast_distribution]
        expect(dist['LOW']).to eq(1)
        expect(dist['MED']).to eq(1)
        expect(dist['HIGH']).to eq(1)
        expect(dist['CRITICAL']).to eq(1)
        expect(dist['unknown']).to eq(1)
      end
    end
  end

  describe '#gaia_reflection' do
    it 'bounds the shared workflow evidence and separates pending, filtered and confirmed deliveries' do
      route = make_synapse(status: 'active', confidence: 0.8)
      model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
      model.create(synapse_id: route.id, downstream_outcome: 'success', created_at: Time.now - 7200)
      model.create(synapse_id: route.id, passed_attention: false, transform_success: false)
      model.create(synapse_id: route.id, passed_attention: true, transform_success: false)
      model.create(synapse_id: route.id, task_id: 17, target_runner_class: 'Target', target_function: 'save', transform_success: true)
      model.create(synapse_id: route.id, task_id: 18, target_runner_class: 'Target', target_function: 'save', downstream_outcome: 'failed')
      review = Legion::Extensions::Synapse::Data::Model::SynapseProposal.create(
        synapse_id: route.id, status: 'pending', trigger: 'proactive', proposal_type: 'route_change', challenge_state: 'review_only'
      )
      report = reporter.gaia_reflection
      expect(report[:workflow_outcomes_1h]).to contain_exactly(
        { synapse_id: route.id, runner: 'Target', function: 'save', signals: 2, outcomes: { pending: 1, failed: 1 } },
        { synapse_id: route.id, signals: 2, outcomes: { filtered: 1, transform_failed: 1 } }
      )
      expect(report[:pending_reviews].first).to include(id: review.id, synapse_id: route.id, proposal_type: 'route_change')
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { routing_sample_limit: 1 } } }) do
        expect(reporter.gaia_reflection[:workflow_outcomes_1h].first[:outcomes]).to eq(failed: 1)
      end
      Legion::Settings.with_overlay(extensions: { synapse: { proposals: { routing_sample_limit: 0 } } }) do
        expect(reporter.gaia_reflection).to include(workflow_outcomes_1h: [], pending_reviews: [])
      end
    end

    let(:synapse) { make_synapse }

    it 'never transfers outcome counts between different destinations on the same synapse' do
      model = Legion::Extensions::Synapse::Data::Model::SynapseSignal
      model.create(synapse_id: synapse.id, task_id: 31, target_runner_class: 'Source', target_function: 'apply', downstream_outcome: 'success')
      model.create(synapse_id: synapse.id, task_id: 32, target_runner_class: 'Other', target_function: 'apply', downstream_outcome: 'failed')
      model.create(synapse_id: synapse.id, task_id: 33, target_runner_class: 'Other', target_function: 'retry')
      model.create(synapse_id: synapse.id, downstream_outcome: 'failed')
      expect(reporter.gaia_reflection[:workflow_outcomes_1h]).to contain_exactly(
        { synapse_id: synapse.id, runner: 'Source', function: 'apply', signals: 1, outcomes: { success: 1 } },
        { synapse_id: synapse.id, runner: 'Other', function: 'apply', signals: 1, outcomes: { failed: 1 } },
        { synapse_id: synapse.id, runner: 'Other', function: 'retry', signals: 1, outcomes: { pending: 1 } },
        { synapse_id: synapse.id, signals: 1, outcomes: { failed: 1 } }
      )
    end

    it 'returns success true' do
      result = reporter.gaia_reflection
      expect(result[:success]).to be true
    end

    it 'includes summary' do
      result = reporter.gaia_reflection
      expect(result[:summary]).to be_a(Hash)
      expect(result[:summary][:success]).to be true
    end

    it 'includes mutations_1h count' do
      result = reporter.gaia_reflection
      expect(result[:mutations_1h]).to be_a(Integer)
    end

    it 'includes mutation_types tally' do
      result = reporter.gaia_reflection
      expect(result[:mutation_types]).to be_a(Hash)
    end

    it 'includes mutation_triggers tally' do
      result = reporter.gaia_reflection
      expect(result[:mutation_triggers]).to be_a(Hash)
    end

    context 'with recent mutations' do
      before do
        2.times do
          Legion::Extensions::Synapse::Data::Model::SynapseMutation.create(
            synapse_id:    synapse.id,
            version:       2,
            mutation_type: 'confidence_changed',
            trigger:       'manual',
            outcome:       nil
          )
        end
        Legion::Extensions::Synapse::Data::Model::SynapseMutation.create(
          synapse_id:    synapse.id,
          version:       3,
          mutation_type: 'route_changed',
          trigger:       'gaia',
          outcome:       nil
        )
      end

      it 'counts recent mutations' do
        result = reporter.gaia_reflection
        expect(result[:mutations_1h]).to eq(3)
      end

      it 'tallies mutation types' do
        result = reporter.gaia_reflection
        expect(result[:mutation_types]['confidence_changed']).to eq(2)
        expect(result[:mutation_types]['route_changed']).to eq(1)
      end

      it 'tallies mutation triggers' do
        result = reporter.gaia_reflection
        expect(result[:mutation_triggers]['manual']).to eq(2)
        expect(result[:mutation_triggers]['gaia']).to eq(1)
      end
    end
  end
  describe '#review_workflow' do
    it 'requires task and parent lineage identifiers' do
      expect { reporter.review_workflow(status: 'ready') }.to raise_error(ArgumentError, /task_id/)
      expect { reporter.review_workflow(status: 'ready', task_id: 1) }.to raise_error(ArgumentError, /parent_id/)
    end
  end
end
