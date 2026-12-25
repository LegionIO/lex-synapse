# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/synapse/helpers/issue_evidence'

RSpec.describe Legion::Extensions::Synapse::Helpers::IssueEvidence do
  let(:repository) { 'Example/widgets' }
  let(:created) { '2024-01-01T00:00:00Z' }
  let(:merged) { '2024-01-04T10:00:00Z' }
  let(:closed) { '2024-01-04T10:00:02Z' }
  let(:observed) { '2024-01-05T00:00:00Z' }
  let(:sha) { 'a' * 40 }
  let(:closer) { { repository: repository, number: 5, sha: sha, at: '2024-01-04T10:00:03Z' } }
  let(:link) do
    { number: 2, created_at: created, state: 'CLOSED', state_reason: 'COMPLETED', closed_at: closed, reopened_at: nil, closer: closer }
  end
  let(:opening) do
    { signal_id: 1, parent_id: 1, task_id: 2, state: 'OPEN', kind: 'open_issue', number: 2, repository: repository, created_at: created,
      revision: created, occurred_at: created, verified: false, event_id: 'issue-2' }
  end
  let(:change) do
    { signal_id: 2, parent_id: 3, task_id: 4, state: 'MERGED', kind: 'merged_pull_request', number: 5, repository: repository, revision: sha,
      occurred_at: merged, head_sha: 'b' * 40, closes: [2], issue_links: { truncated: false, observed_at: observed, issues: [link] },
      verified: true, success: true, event_id: 'change-5' }
  end

  def assess(record:, **offer)
    review = described_class.new(observations: [opening, record])
    inputs = review.prediction(source: opening).merge(through_signal_id: 1, after_task_id: 2, issued_at: Time.iso8601(created).to_i, **offer)
    review.next_result(source: opening, inputs: inputs)
  end

  def with_link(**fields)
    change.merge(issue_links: change[:issue_links].merge(issues: [link.merge(fields)]))
  end

  it 'requires the closing merge and verified checks on that pull request head' do
    expect(assess(record: change)).to include(status: 'verified_closure', issue_number: 2, change_number: 5,
                                              revision: sha, head_sha: 'b' * 40, task_id: 4, backfill: false)
    expect(assess(record: change.merge(success: false))).to include(status: 'rejected_checks')
    expect(assess(record: change.merge(verified: false))).to include(status: 'pending')
    expect(assess(record: change, issued_at: Time.iso8601(observed).to_i)).to include(backfill: true)
  end

  it 'never grades a source, queued job or previously accepted signal against itself' do
    expect(assess(record: change, through_signal_id: change[:signal_id])).to be_nil
    expect(assess(record: change, after_task_id: change[:parent_id])).to be_nil
    expect(assess(record: change.merge(occurred_at: '2023-12-31T23:59:59Z'))).to be_nil
    expect(assess(record: change.merge(closes: []))).to be_nil
  end

  it 'enforces the original task and signal boundaries when a linked opening has no question' do
    source = change.merge(signal_id: 1, parent_id: 1, task_id: 2, number: 4, event_id: 'change-4', revision: 'c' * 40,
                          occurred_at: '2023-12-31T00:00:00Z', closes: [], issue_links: change[:issue_links].merge(issues: []))
    issue = opening.merge(signal_id: 2, parent_id: 3, task_id: 4)
    answer = change.merge(signal_id: 3, parent_id: 5, task_id: 6)
    group = described_class.new(observations: [source, issue, answer], issued: [source[:signal_id]])
    inputs = group.prediction(source: source).merge(through_signal_id: 1, after_task_id: 1, issued_at: Time.iso8601(created).to_i)
    expect(group.next_result(source: source, inputs: inputs)).to include(task_id: answer[:task_id])
    expect(group.next_result(source: source, inputs: inputs.merge(through_signal_id: answer[:signal_id]))).to be_nil
    expect(group.next_result(source: source, inputs: inputs.merge(after_task_id: answer[:parent_id]))).to be_nil
  end

  it 'keeps a reference claim without independent evidence unconfirmed' do
    expect(assess(record: with_link(closer: nil))).to include(status: 'unconfirmed')
    expect(assess(record: with_link(closer: closer.merge(repository: 'Example/other')))).to include(status: 'unconfirmed')
    expect(assess(record: with_link(closer: closer.merge(number: 12)))).to include(status: 'unconfirmed')
    expect(assess(record: with_link(closer: closer.merge(sha: 'b' * 40)))).to include(status: 'unconfirmed')
    expect(assess(record: with_link(state_reason: 'NOT_PLANNED'))).to include(status: 'unconfirmed')
    expect(assess(record: with_link(closed_at: created))).to include(status: 'unconfirmed')
    expect(assess(record: change.merge(issue_links: change[:issue_links].merge(truncated: true)))).to include(status: 'unconfirmed')
  end

  it 'distinguishes a pending issue, reopening and withdrawal after validation' do
    expect(assess(record: with_link(state: 'OPEN', closed_at: nil, closer: nil))).to include(status: 'open')
    expect(assess(record: with_link(state: 'OPEN', closed_at: nil, closer: nil, reopened_at: observed))).to include(status: 'reopened')
    later = opening.merge(signal_id: 3, parent_id: 5, task_id: 6, revision: observed, occurred_at: observed, reopened_at: observed)
    group = described_class.new(observations: [change, opening, later])
    expect(group.current_status(result: assess(record: change))).to eq('reopened')
    expect(group.candidates).to include(later)
  end

  it 'compares successive observations without manufacturing an earlier open issue' do
    sample = change.merge(number: 4, signal_id: 1, parent_id: 1, task_id: 2, closes: [], issue_links: change[:issue_links].merge(issues: []))
    group = described_class.new(observations: [sample, change])
    expect(group.prediction(source: sample)).to eq(basis: 'next_measurement', prediction: 'insufficient')
    expect(group.prediction(source: change)).to eq(basis: 'next_measurement', prediction: 'usable')
    inputs = { basis: 'next_measurement', through_signal_id: 1, after_task_id: 2, issued_at: Time.iso8601(observed).to_i }
    outcome = group.next_result(source: sample, inputs: inputs)
    expect(outcome).to include(status: 'verified_closure', change_number: 5, issue_number: 2, backfill: true)
    expect(outcome).not_to have_key(:issue_evidence_id)
  end
end
