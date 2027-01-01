# frozen_string_literal: true

require 'spec_helper'
require 'legion/workflow/gaia_review'

RSpec.describe Legion::Workflow::GaiaReview do
  let(:entry) { File.expand_path('../../../lib/legion/workflow/gaia_review.rb', __dir__) }

  it 'aliases the Synapse-owned workflow policy for legacy callers' do
    expect(described_class).to equal(Legion::Extensions::Synapse::Workflow::GaiaReview)
  end

  it 'does not replace an already loaded Host definition' do
    existing = Class.new
    stub_const('Legion::Workflow::GaiaReview', existing)

    load entry

    expect(Legion::Workflow::GaiaReview).to equal(existing)
  end
end
