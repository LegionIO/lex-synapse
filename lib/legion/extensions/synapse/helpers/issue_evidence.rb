# frozen_string_literal: true

require 'time'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Synapse
      module Helpers
        # One registered route, tenant, repository and route version. A claim
        # about an open issue needs that exact issue. A reference-quality
        # forecast compares successive unseen changes, including backfill.
        class IssueEvidence
          include Legion::Logging::Helper

          def initialize(observations:, issued: nil, **)
            ordered = observations.select { |row| valid_observation?(row: row) }.sort_by { |row| row[:signal_id] }
            @changes, @issues = ordered.partition { |row| row[:kind] == 'merged_pull_request' }
            @revisions = @issues.group_by { |row| row[:number] }
            @latest = @revisions.transform_values { |rows| rows.max_by { |row| row.values_at(:occurred_at, :signal_id) } }
            @targets = @changes.group_by { |row| question_for(change: row, issued: issued) }
          end

          def candidates(claimed: [], **)
            # Keep one current revision per issue. Work left after a busy
            # poll remains eligible on later cycles, in delivery order.
            issue = @latest.values.sort_by { |row| row[:signal_id] }.find do |row|
              next false if block_given? && !yield(row)

              !claimed.include?(row[:signal_id]) && @changes.none? { |item| matches?(issue: row, change: item) }
            end
            sample = @changes.reverse_each.find { |item| (!block_given? || yield(item)) && decision(change: item) }
            [issue, sample].compact
          end

          def prediction(source:, **)
            return unless valid_observation?(row: source)
            return { basis: 'observed_issue', prediction: 'usable' } if source[:kind] == 'open_issue'

            result = decision(change: source)
            return unless result

            { basis: 'next_measurement', prediction: result[:status] == 'verified_closure' ? 'usable' : 'insufficient' }
          end

          def next_result(source:, inputs:, recorded_signal_id: nil, **)
            issue = source if inputs[:basis] == 'observed_issue'
            owner = issue&.fetch(:signal_id)
            waiting = nil
            @targets.fetch(owner, []).each do |change|
              next unless change[:signal_id] > inputs[:through_signal_id] && change[:parent_id] > inputs[:after_task_id]
              # Earlier releases reserved merges for every observed opening.
              # On replay, skip only newly available matches ahead of a saved grade.
              next if recorded_signal_id && change[:signal_id] < recorded_signal_id && question_for(change: change) != owner
              next if block_given? && !yield(change)

              result = classify(change: change, issue: issue)
              return result.merge(details(change: change, issued_at: inputs[:issued_at])) if final?(result: result)

              waiting ||= result.merge(details(change: change, issued_at: inputs[:issued_at]))
            end
            waiting
          end

          def superseded?(source:, **)
            source[:kind] == 'open_issue' && @latest[source[:number]] != source
          end

          def final?(result:, **)
            result && %w[verified_closure rejected_checks no_reference reopened].include?(result[:status])
          end

          def current_status(result:, **)
            return result[:status] unless result[:status] == 'verified_closure'

            later = @issues.any? { |item| item[:number] == result[:issue_number] && item[:occurred_at] >= result[:closed_at] }
            later ? 'reopened' : result[:status]
          end

          private

          def valid_observation?(row:)
            return false unless timestamp?(value: row[:occurred_at])
            if row[:kind] == 'open_issue'
              return row[:revision] == row[:occurred_at] && timestamp?(value: row[:created_at]) && row[:created_at] <= row[:occurred_at]
            end

            row[:closes].is_a?(Array) && row[:closes].all? { |id| id.is_a?(Integer) && id.positive? }
          end

          def question_for(change:, issued: nil)
            # An issued question retains priority even if its origin expires.
            # Other openings can establish a reopening but cannot reserve a merge.
            change[:closes].flat_map { |id| @revisions.fetch(id, []) }
                           .select { |item| !issued || issued.include?(item[:signal_id]) }
                           .select { |item| item[:signal_id] < change[:signal_id] && item[:occurred_at] <= change[:occurred_at] }
                           .max_by { |item| item.values_at(:occurred_at, :signal_id) }&.fetch(:signal_id)
          end

          def matches?(issue:, change:)
            change[:closes].include?(issue[:number]) && change[:occurred_at] >= issue[:occurred_at]
          end

          def decision(change:)
            result = classify(change: change)
            result if final?(result: result)
          end

          def details(change:, issued_at:)
            change.slice(:task_id, :parent_id, :signal_id, :revision, :head_sha, :checks).merge(
              change_number: change[:number], change_evidence_id: change[:event_id], merged_at: change[:occurred_at],
              backfill: Time.iso8601(change[:occurred_at]).to_i <= issued_at
            )
          end

          def classify(change:, issue: nil)
            return { status: 'pending' } unless change[:verified]

            links = change[:issue_links]
            return { status: 'unconfirmed' } unless complete?(links: links, change: change)
            return { status: 'no_reference' } if links[:issues].empty?

            candidates = links[:issues].filter_map do |row|
              next if issue && row[:number] != issue[:number]

              classify_link(change: change, row: row, observed: links[:observed_at], issue: issue)
            end
            candidates.find { |row| row[:status] == 'verified_closure' } || candidates.first || { status: 'unconfirmed' }
          end

          def complete?(links:, change:)
            return false unless links.is_a?(Hash) && links[:truncated] == false && timestamp?(value: links[:observed_at])
            return false unless links[:observed_at] >= change[:occurred_at] && links[:issues].is_a?(Array)
            return false unless links[:issues].all?(Hash) && change[:closes].uniq == change[:closes]

            links[:issues].map { |row| row[:number] } == change[:closes]
          end

          def classify_link(change:, row:, observed:, issue:)
            result = { status: 'unconfirmed', issue_number: row[:number] }
            return result unless timestamp?(value: row[:created_at]) && row[:created_at] <= change[:occurred_at]
            return result if issue && row[:created_at] != issue[:created_at]

            if row[:state] == 'OPEN'
              reopened = timestamp?(value: row[:reopened_at]) && row[:reopened_at].between?(change[:occurred_at], observed)
              return result.merge(status: reopened ? 'reopened' : 'open')
            end
            return result unless closure?(change: change, row: row, observed: observed)
            return result if issue && row[:closed_at] <= issue[:occurred_at]

            result.merge(status: change[:success] ? 'verified_closure' : 'rejected_checks', closed_at: row[:closed_at])
          end

          def closure?(change:, row:, observed:)
            return false unless row[:state] == 'CLOSED' && row[:state_reason] == 'COMPLETED'
            return false unless timestamp?(value: row[:closed_at]) && row[:closed_at].between?(change[:occurred_at], observed)
            return false if row[:reopened_at] && (!timestamp?(value: row[:reopened_at]) || row[:reopened_at] >= row[:closed_at])

            closer = row[:closer]
            return false unless closer.is_a?(Hash) && closer[:repository] == change[:repository] && closer[:sha] == change[:revision]
            return false if closer[:number] && closer[:number] != change[:number]

            timestamp?(value: closer[:at]) && closer[:at].between?(change[:occurred_at], observed)
          end

          def timestamp?(value:)
            value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/) && Time.iso8601(value).utc?
          rescue ArgumentError => e
            handle_exception(e, level: :warn, operation: :read_issue_time)
            false
          end
        end
      end
    end
  end
end
