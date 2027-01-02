# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'legion/extensions/synapse/client'

RSpec.describe Legion::Extensions::Synapse, 'settings registration' do
  it 'merges standalone defaults into a partial configuration and restores them on reload before a database is connected' do
    script = <<~RUBY
      require 'tempfile'
      require 'legion/settings'
      Tempfile.create(['synapse-settings', '.json']) do |file|
        file.write(Legion::JSON.dump({
          extensions: {
            sample: { keep: 1 },
            synapse: {
              confidence: { starting_scores: { explicit: 0.2 }, related_topic_weight: 0 },
              proposals: { enabled: false }, challenge: { enabled: false, impact_weights: { transform_mutation: 0 } },
              blast_radius: { multipliers: { high: 0.25 } }
            }
          }
        }))
        file.flush
        Legion::Settings.load(config_file: file.path, force: true)
        require 'legion/extensions/synapse/helpers/confidence'
        require 'legion/extensions/synapse/client'
        require 'legion/extensions/synapse'
        abort 'standalone client loaded the host CLI' if defined?(Legion::CLI)
        confidence = Legion::Extensions::Synapse::Helpers::Confidence
        proposals = Legion::Extensions::Synapse::Helpers::Proposals
        client = Legion::Extensions::Synapse::Client.new
        abort 'explicit score lost' unless confidence.starting_score(origin: :explicit) == 0.2
        abort 'nested defaults missing' unless confidence.starting_score(origin: :emergent) == 0.3
        abort 'zero lost' unless client.settings[:confidence][:related_topic_weight].zero?
        abort 'false lost' if proposals.reactive? || client.settings[:challenge][:enabled]
        abort 'observation default missing' unless client.settings[:enabled] == true
        abort 'crystallize default missing' unless client.settings[:crystallize][:enabled] == true
        abort 'default impact missing' unless client.settings[:challenge][:impact_weights][:route_change] == 0.8
        abort 'explicit weight lost' unless client.settings[:challenge][:impact_weights][:transform_mutation].zero?
        abort 'wrong blast multiplier' unless client.blast_multiplier_for('HIGH') == 0.25
        abort 'sibling missing' unless Legion::Settings[:extensions][:sample][:keep] == 1
        file.rewind
        file.truncate(0)
        file.write(Legion::JSON.dump({ extensions: { synapse: { confidence: { decay_rate: 0.4 } } } }))
        file.flush
        Legion::Settings.reload!
        abort 'old value retained' unless confidence.starting_score(origin: :explicit) == 0.7
        abort 'no default after reload' unless proposals.reactive?
        abort 'observation default lost after reload' unless client.settings[:enabled] == true
        abort 'crystallize default lost after reload' unless client.settings[:crystallize][:enabled] == true
        abort 'wrong decay after reload' unless confidence.decay(confidence: 1.0) == 0.4
        abort 'stale impact' unless client.settings[:challenge][:impact_weights][:transform_mutation] == 0.5
        abort 'stale multiplier' unless client.blast_multiplier_for('HIGH') == 2.0
        abort 'wrong client scope' if client.settings.key?(:client)
      end
    RUBY
    stdout, stderr, status = Open3.capture3({ 'LEGION_DNS_BOOTSTRAP' => 'false' }, RbConfig.ruby, '-Ilib', '-e', script)
    expect(status.success?).to be(true), "#{stdout}#{stderr}"
  end

  it 'keeps concurrent request overrides scoped to each reader' do
    ready = Queue.new
    release = Queue.new
    readers = [0.125, 0.75].map do |rate|
      Thread.new do
        Legion::Settings.with_overlay(extensions: { synapse: { confidence: { decay_rate: rate } } }) do
          ready << true
          release.pop
          Legion::Extensions::Synapse::Helpers::Confidence.decay(confidence: 1.0)
        end
      end
    end
    2.times { ready.pop }
    2.times { release << true }
    expect(readers.map(&:value)).to eq([0.125, 0.75])
    expect(Legion::Extensions::Synapse::Helpers::Confidence.decay(confidence: 1.0)).to eq(0.998)
  end
end
