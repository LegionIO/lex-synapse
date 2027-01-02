# frozen_string_literal: true

require 'spec_helper'
require 'stringio'
require 'tempfile'
$LOAD_PATH.unshift(File.expand_path('../../../../support/host_cli', __dir__))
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

  it 'runs status and history with no relationship selection' do
    %w[status history].each do |command|
      policy = instance_double(Legion::Extensions::Synapse::Workflow::GaiaReview, call: { success: true, status: :enabled })
      allow(Legion::Extensions::Synapse::Workflow::GaiaReview).to receive(:new).and_return(policy)
      allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])

      capture_output { described_class.start([command, '--json']) }

      expect(Legion::Extensions::Synapse::Workflow::GaiaReview).to have_received(:new).with(mode: command.to_sym, dry_run: false)
      expect(policy).to have_received(:call).with(expected_revision: nil, chain_id: nil, relationship_ids: [])
    end
  end

  it 'formats invalid legacy mode combinations and exits before connecting or invoking policy' do
    stub_const('Legion::CLI::Error', Class.new(StandardError))
    formatter = double('formatter', error: nil)
    allow(Legion::CLI::Output::Formatter).to receive(:new).and_return(formatter)
    expect(Legion::CLI::Connection).not_to receive(:with_shared_data)
    expect(Legion::Extensions::Synapse::Workflow::GaiaReview).not_to receive(:new)

    [%w[gaia-review --status --enable], %w[gaia-review --history --dry-run]].each do |arguments|
      expect { described_class.start(arguments) }.to raise_error(SystemExit) { |error| expect(error.status).to eq(1) }
    end
    expect(formatter).to have_received(:error).with(/Choose only one/)
    expect(formatter).to have_received(:error).with(/Use --dry-run only/)
  end

  it 'renders the exact stored install receipt through trailing status JSON' do
    receipt = { success: true, adopted_before: [{ before: { id: 41 }, after: { id: 41, chain_id: 2 } }] }
    policy = instance_double(Legion::Extensions::Synapse::Workflow::GaiaReview,
                             call: { success: true, status: :enabled, install_receipt: receipt })
    formatter = instance_double(Legion::CLI::Output::Formatter, json_mode: true)
    allow(Legion::Extensions::Synapse::Workflow::GaiaReview).to receive(:new).and_return(policy)
    allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])
    expect(Legion::CLI::Output::Formatter).to receive(:new).with(json: true, color: anything).and_return(formatter)
    expect(formatter).to receive(:json).with(include(install_receipt: receipt))

    described_class.start(%w[status --json])
  end

  it 'keeps explicit enable IDs while parsing a dry run read-only' do
    policy = instance_double(Legion::Extensions::Synapse::Workflow::GaiaReview, call: { success: true, status: :proposed })
    allow(Legion::Extensions::Synapse::Workflow::GaiaReview).to receive(:new).and_return(policy)
    allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])

    capture_output do
      described_class.start(['enable', '--dry-run', '--chain-id', '2', '--relationship-ids', '41',
                             '--expected-revision', 'r0', '--scope-kind', 'partnership', '--json'])
    end

    expect(Legion::Extensions::Synapse::Workflow::GaiaReview).to have_received(:new).with(mode: :enable, dry_run: true)
    expect(policy).to have_received(:call).with(expected_revision: 'r0', chain_id: 2, relationship_ids: [41], scope_kind: 'partnership')
  end

  it 'passes an exact receipt file and restored revision to the dry-run owner restore' do
    receipt = { success: true, active: true, chain_id: 2, relationship_ids: [41], definition_digest: 'a' * 64, revision: 'b' * 64,
                adopted_before: [{ before: { id: 41 }, after: { id: 41, chain_id: 2 } }] }
    policy = instance_double(Legion::Extensions::Synapse::Workflow::GaiaReview, call: { success: true, status: :proposed })
    allow(Legion::Extensions::Synapse::Workflow::GaiaReview).to receive(:new).and_return(policy)
    allow(Legion::Data::Models).to receive(:loaded_models).and_return(%w[extension runner function relationship task chain])

    Tempfile.create(['synapse-install-receipt', '.json']) do |file|
      file.write(Legion::JSON.dump(receipt))
      file.flush
      capture_output do
        described_class.start(['restore', '--dry-run', '--expected-revision', 'c' * 64, '--install-receipt-file', file.path, '--json'])
      end
    end

    expect(Legion::Extensions::Synapse::Workflow::GaiaReview).to have_received(:new).with(mode: :restore, dry_run: true)
    expect(policy).to have_received(:call).with(expected_revision: 'c' * 64, chain_id: nil, relationship_ids: [], install_receipt: receipt)
  end
end
