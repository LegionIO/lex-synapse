# frozen_string_literal: true

require 'thor'
require 'legion/logging/helper'
require 'legion/extensions/synapse/workflow/gaia_review'

module Legion
  module Extensions
    module Synapse
      module CLI
        class GaiaReview < Thor
          include Legion::Logging::Helper

          def self.exit_on_failure?(**) = true

          class_option :json, type: :boolean, default: false, desc: 'Output as JSON'
          class_option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          class_option :config_dir, type: :string, desc: 'Config directory path'
          desc 'status', 'Inspect the existing workflow without changing it'
          option :json, type: :boolean, default: false, desc: 'Output as JSON'
          option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          option :config_dir, type: :string, desc: 'Config directory path'
          def status(**)
            execute_review(mode: :status)
          end

          desc 'history', 'Show verified reviews and delivery grades'
          option :json, type: :boolean, default: false, desc: 'Output as JSON'
          option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          option :config_dir, type: :string, desc: 'Config directory path'
          def history(**)
            execute_review(mode: :history)
          end

          desc 'enable', 'Enable the review through the native workflow Loader'
          option :json, type: :boolean, default: false, desc: 'Output as JSON'
          option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          option :config_dir, type: :string, desc: 'Config directory path'
          option :dry_run, type: :boolean, default: false, desc: 'Preview without writing'
          option :expected_revision, type: :string, desc: 'Current native stored graph revision'
          option :scope_kind, type: :string, desc: 'Explicit scope kind from the selected workflow owner'
          option :chain_id, type: :numeric, desc: 'Existing target chain for the review relationship'
          option :relationship_ids, type: :array, default: [], desc: 'Existing review relationship IDs to retain'
          def enable(**)
            execute_review(mode: :enable)
          end

          desc 'disable', 'Disable the review while retaining identities and history'
          option :json, type: :boolean, default: false, desc: 'Output as JSON'
          option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          option :config_dir, type: :string, desc: 'Config directory path'
          option :dry_run, type: :boolean, default: false, desc: 'Preview without writing'
          option :expected_revision, type: :string, desc: 'Current native stored graph revision'
          option :chain_id, type: :numeric, desc: 'Existing target chain for the review relationship'
          option :relationship_ids, type: :array, default: [], desc: 'Existing review relationship IDs to retain'
          def disable(**)
            execute_review(mode: :disable)
          end

          desc 'restore', 'Clear a verified stale observer binding after native legacy restoration'
          option :json, type: :boolean, default: false, desc: 'Output as JSON'
          option :no_color, type: :boolean, default: false, desc: 'Disable color output'
          option :config_dir, type: :string, desc: 'Config directory path'
          option :dry_run, type: :boolean, default: false, desc: 'Validate without clearing the binding'
          option :expected_revision, type: :string, desc: 'Current restored native graph revision'
          option :install_receipt_file, type: :string, desc: 'Exact Loader install receipt JSON file'
          def restore(**)
            execute_review(mode: :restore)
          end

          desc 'gaia-review', 'Inspect or enable the ready-goal review through Tasker and Synapse'
          option :status, type: :boolean, desc: 'Inspect the existing workflow without changing it (default)'
          option :history, type: :boolean, desc: 'Show verified reviews and delivery grades'
          option :enable, type: :boolean, desc: 'Enable the review through the native workflow Loader'
          option :disable, type: :boolean, desc: 'Disable the review while retaining identities and history'
          option :restore, type: :boolean, desc: 'Clear a verified stale observer binding after native legacy restoration'
          option :dry_run, type: :boolean, desc: 'Preview without writing (defaults to enable)'
          option :expected_revision, type: :string, desc: 'Current native stored graph revision'
          option :chain_id, type: :numeric, desc: 'Existing target chain for the review relationship'
          option :relationship_ids, type: :array, default: [], desc: 'Existing review relationship IDs to retain'
          option :scope_kind, type: :string, desc: 'Explicit scope kind from the selected workflow owner for --enable'
          option :install_receipt_file, type: :string, desc: 'Exact Loader install receipt JSON file for --restore'
          def gaia_review(**)
            execute_review(mode: nil)
          end
          default_task :status

          no_commands do
            def execute_review(mode:)
              require 'legion/cli/connection'
              require 'legion/cli/output'

              out = Legion::CLI::Output::Formatter.new(json:  options[:json] || parent_options&.[](:json),
                                                       color: !(options[:no_color] || parent_options&.[](:no_color)))
              mode ||= selected_mode
              raise Legion::CLI::Error, 'Use --dry-run only with enable, disable or restore' if options[:dry_run] && %i[status history].include?(mode)

              configure_directory
              plan = Legion::Extensions::Synapse::Workflow::GaiaReview.new(mode: mode, dry_run: options[:dry_run] == true)
              result = Legion::CLI::Connection.with_shared_data(read_only: %i[status history].include?(mode) || options[:dry_run] == true) do
                required = %w[extension runner function relationship task chain]
                Legion::Data.load_models unless (required - Array(Legion::Data::Models.loaded_models)).empty?
                inputs = { expected_revision: options[:expected_revision], chain_id: positive_id(value: options[:chain_id], name: 'chain_id'),
                           relationship_ids: Array(options[:relationship_ids]).map { |id| positive_id(value: id, name: 'relationship_ids') } }
                inputs[:scope_kind] = options[:scope_kind] if options[:scope_kind]
                inputs[:install_receipt] = install_receipt(mode: mode) if mode == :restore
                plan.call(**inputs)
              end
              render_result(out: out, mode: mode, result: result)
              raise SystemExit, 1 unless result[:success]

              result
            rescue Legion::CLI::Error, Legion::Extensions::Synapse::Workflow::GaiaReview::Conflict, Sequel::DatabaseError => e
              handle_exception(e, level: :warn, operation: :gaia_review)
              out.error(e.message)
              raise SystemExit, 1, cause: nil
            end

            private :execute_review
          end

          no_commands do
            def install_receipt(mode:)
              return unless mode == :restore

              path = options[:install_receipt_file]
              raise Legion::CLI::Error, 'An exact Loader install receipt file is required for restore' unless path.is_a?(String) && ::File.file?(path)
              raise Legion::CLI::Error, 'The selected Loader install receipt exceeds 64 KiB' if ::File.size(path) > 65_536

              Legion::JSON.load(::File.read(path))
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: :read_install_receipt)
              raise Legion::CLI::Error, 'The selected Loader install receipt must contain one JSON object'
            rescue Errno::ENOENT, Errno::EACCES, Errno::EISDIR => e
              handle_exception(e, level: :warn, operation: :read_install_receipt)
              raise Legion::CLI::Error, 'The selected Loader install receipt must be a readable local file'
            end

            private :install_receipt
          end

          no_commands do
            def render_result(out:, mode:, result:)
              if out.json_mode
                out.json(result)
              elsif mode == :history
                show_review_history(out: out, result: result)
              else
                out.detail(result.except(:eligible_workflow_count))
                show_eligible_workflows(out: out, result: result)
              end
            end

            def selected_mode
              modes = %i[status history enable disable restore].select { |name| options[name] }
              raise Legion::CLI::Error, 'Choose only one of --status, --history, --enable, --disable or --restore' if modes.size > 1
              if options[:dry_run] && (options[:status] || options[:history])
                raise Legion::CLI::Error,
                      'Use --dry-run only with --enable, --disable or --restore'
              end

              modes.first || (options[:dry_run] ? :enable : :status)
            end

            def configure_directory
              directory = options[:config_dir] || parent_options&.[](:config_dir)
              return unless directory

              raise Legion::CLI::Error, 'The selected config directory does not exist' if directory.strip.empty? || !Dir.exist?(File.expand_path(directory))

              Legion::CLI::Connection.config_dir = directory
            end

            def positive_id(value:, name:)
              return if value.nil?
              return value if value.is_a?(Integer) && value.positive?
              return value.to_i if value.is_a?(String) && value.match?(/\A[1-9]\d*\z/)

              raise Legion::CLI::Error, "#{name} must contain positive integers"
            end

            private :render_result, :selected_mode, :configure_directory, :positive_id
          end

          no_commands do
            def show_eligible_workflows(out:, result:)
              count = result[:eligible_workflow_count]
              return if count.nil?

              out.detail({ 'Eligible independent workflows' => count })
              return unless count.zero?

              out.info('To enroll intended workflows, add their approved relationship IDs to extensions.synapse.crystallize.relationship_ids.')
            end

            def show_review_history(out:, result:)
              out.header('GAIA workflow review')
              out.detail({ 'Status' => result[:status], 'Relationship ID' => result[:relationship_id], 'Synapse ID' => result[:synapse_id],
                           'Verified reviews' => result[:review_count], 'Challenges' => result[:challenge_count] })
              show_eligible_workflows(out: out, result: result)
              return out.info('No Synapse route is enrolled for GAIA review.') if result[:evidence] == :not_enrolled
              return out.info('The review workflow is disabled. Its history is retained.') if result[:evidence] == :disabled
              return out.info('No verified review tasks in the current window.') if result[:reviews].empty?

              rows = result[:reviews].map { |review| review.values_at(:task_id, :measured, :check_count, :recovery_count) }
              out.table(['Review task', 'Measured', 'Checks', 'Recoveries'], rows)
              return out.info('The latest review completed with no eligible deliveries to measure.') unless result[:reviews].first[:measured]
              return out.info('No verified challenges in the latest review.') if result[:challenges].empty?

              outcomes = result[:challenges].any? { |entry| entry.key?(:predicted_outcome) }
              headers = ['Review task', 'Synapse', 'Proposal', 'Challenge', 'Verdict']
              headers.push('Predicted', 'Observed') if outcomes
              rows = result[:challenges].map do |entry|
                values = entry.values_at(:review_task_id, :synapse_id, :proposal_id, :challenge_id, :verdict)
                values.push(entry[:predicted_outcome] || 'unknown', entry[:observed_outcome] || 'unknown') if outcomes
                values << (entry[:grade] || 'pending')
              end
              out.table(headers << 'Grade', rows)
            end

            private :show_eligible_workflows, :show_review_history
          end
        end
      end
    end
  end
end
