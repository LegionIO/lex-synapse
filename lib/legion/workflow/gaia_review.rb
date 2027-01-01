# frozen_string_literal: true

require 'legion/extensions/synapse/workflow/gaia_review'

module Legion
  module Workflow
    GaiaReview = Legion::Extensions::Synapse::Workflow::GaiaReview unless const_defined?(:GaiaReview, false)
  end
end
