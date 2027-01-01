# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'legion/extensions/synapse/cli/gaia_review'

RSpec.describe Legion::Extensions::Synapse::CLI::GaiaReview do
  def capture_output
    previous_stdout = $stdout
    previous_stderr = $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    yield
    $stdout.string + $stderr.string
  ensure
    $stdout = previous_stdout
    $stderr = previous_stderr
  end

  it 'registers the first-class enable dry-run controls through Thor help' do
    output = capture_output { described_class.start(%w[help enable]) }

    expect(output).to include('Usage:', '--dry-run', '--expected-revision', '--chain-id', '--relationship-ids')
  end
end
