# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse'

RSpec.describe Legion::Extensions::Synapse do
  it 'keeps transport and remote job dispatch enabled for the routing extension' do
    expect(described_class.data_required?).to be(true)
    expect(described_class.transport_required?).to be(true)
    expect(described_class.remote_invocable?).to be(true)
    expect(Legion::Extensions::Synapse::Runners::Evaluate.public_instance_methods(false)).to include(:evaluate)
    expect(Legion::Extensions::Synapse::Runners::Pain.public_instance_methods(false)).to include(:handle_pain)
  end

  it 'opts only diagnostic runners into deferred tool discovery' do
    expect(described_class.mcp_tools?).to be(false)
    expect(described_class.mcp_tools_deferred?).to be(true)
    exposed = Legion::Extensions::Synapse::Runners.constants(false).filter_map do |name|
      runner = Legion::Extensions::Synapse::Runners.const_get(name, false)
      next unless runner.respond_to?(:mcp_tools?) && runner.mcp_tools?

      expect(runner.methods(false)).not_to include(:mcp_tools?)
      runner.public_instance_methods(false).select { |job| runner.definition_for(job).fetch(:mcp_exposed) }
    end

    expect(exposed.flatten).to contain_exactly(:report, :gaia_summary, :gaia_reflection)
    expect(Legion::Extensions::Synapse::Runners::GaiaReport.definition_for(:review_workflow)).to include(remote_invocable: true, mcp_exposed: false)
  end

  it 'keeps the local human reports out of runner, task and tool catalogs' do
    Legion::Extensions::Synapse::Runners.constants(false).each do |name|
      runner = Legion::Extensions::Synapse::Runners.const_get(name, false)
      expect(runner.instance_methods).not_to include(:reported_benefit)
      expect(runner).not_to respond_to(:reported_benefit)
    end
    expect(Legion::Extensions::Synapse::Client.new).not_to respond_to(:reported_benefit)
  end

  it 'has a version number' do
    expect(Legion::Extensions::Synapse::VERSION).not_to be_nil
  end

  it 'has a semantic version string' do
    expect(Legion::Extensions::Synapse::VERSION).to match(/\A\d+\.\d+\.\d+\z/)
  end
end
