# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/in_process'
require 'legion/extensions/synapse/client'
require 'legion/extensions/synapse/transport'
require 'legion/extensions/synapse/transport/exchanges/synapse'
require 'legion/extensions/synapse/transport/exchanges/catalog'
require 'legion/extensions/synapse/transport/queues/evaluate'
require 'legion/extensions/synapse/transport/queues/pain'
require 'legion/extensions/synapse/transport/messages/signal'
require 'legion/extensions/synapse/transport/messages/pain'

RSpec.describe 'Synapse Transport' do
  it 'defines Transport module' do
    expect(Legion::Extensions::Synapse::Transport).to be_a(Module)
  end

  it 'defines additional_e_to_q' do
    bindings = Legion::Extensions::Synapse::Transport.additional_e_to_q
    expect(bindings).to be_an(Array)
    expect(bindings.size).to eq(7)
  end

  it 'declares the two exchange names used by remote dispatch and the function catalog' do
    expect(Legion::Extensions::Synapse::Transport::Exchanges::Synapse.allocate.exchange_name).to eq('lex.synapse')
    expect(Legion::Extensions::Synapse::Transport::Exchanges::Catalog.allocate.exchange_name).to eq('synapse')
    expect(Legion::Extensions::Synapse::Transport::Queues::Evaluate.allocate.queue_name).to eq('synapse.evaluate')
    expect(Legion::Extensions::Synapse::Transport::Queues::Pain.allocate.queue_name).to eq('synapse.pain')
  end

  it 'routes host and catalog keys to the same report subscription exactly once per publication' do
    bindings = Legion::Extensions::Synapse::Transport.e_to_q
    report = bindings.select { |binding| binding[:to] == 'report' }
    expect(report).to contain_exactly(
      { from: 'synapse', to: 'report', routing_key: 'lex.synapse.runners.report.#' },
      { from: 'catalog', to: 'report', routing_key: 'synapse.report.#' }
    )
  end

  it 'delivers the API and catalog report once each through the same Lite queue' do
    session = Legion::Transport::InProcess::Session.new.start
    channel = session.create_channel
    queue = Legion::Transport::InProcess::Queue.new(channel, 'synapse.report')
    exchanges = {
      'synapse' => channel.exchange(Legion::Extensions::Synapse::Transport::Exchanges::Synapse.allocate.exchange_name, type: :topic),
      'catalog' => channel.exchange(Legion::Extensions::Synapse::Transport::Exchanges::Catalog.allocate.exchange_name, type: :topic)
    }
    Legion::Extensions::Synapse::Transport.e_to_q.each do |binding|
      next unless binding[:to] == 'report'

      queue.bind(exchanges.fetch(binding[:from]), routing_key: binding[:routing_key])
    end

    client = Legion::Extensions::Synapse::Client.new
    synapse = client.create(source_function_id: 1, target_function_id: 2)
    delivered = []
    queue.subscribe(manual_ack: false) do |_delivery, _metadata, payload|
      message = Legion::JSON.load(payload)
      delivered << client.report(**message.fetch(:args)) if message[:function] == 'report'
    end

    body = Legion::JSON.dump({ function: 'report', args: { synapse_id: synapse.id } })
    expect(exchanges['catalog'].publish(body, routing_key: 'synapse.report.report')).to include(routed: true)
    expect(delivered.size).to eq(1)
    expect(exchanges['synapse'].publish(body, routing_key: 'lex.synapse.runners.report.report')).to include(routed: true)
    expect(delivered.size).to eq(2)
    expect(delivered).to all(include(success: true, synapse_id: synapse.id))
    expect(exchanges['synapse'].publish(body, routing_key: 'synapse.report.report')).to include(routed: false)
    expect(delivered.size).to eq(2)
  ensure
    synapse&.delete
    session&.close
  end

  it 'keeps the existing evaluation and failure triggers alongside the shared task exchange' do
    expect(Legion::Extensions::Synapse::Transport.additional_e_to_q).to contain_exactly(
      { from: Legion::Transport::Exchanges::Task, to: 'evaluate', routing_key: 'synapse.evaluate' },
      { from: Legion::Transport::Exchanges::Task, to: 'evaluate', routing_key: 'synapse.signal' },
      { from: Legion::Transport::Exchanges::Task, to: 'pain', routing_key: 'synapse.pain' },
      { from: Legion::Transport::Exchanges::Task, to: 'pain', routing_key: 'task.failed' },
      { from: Legion::Transport::Exchanges::Task, to: 'evaluate', routing_key: 'lex.synapse.runners.evaluate.#' },
      { from: Legion::Transport::Exchanges::Task, to: 'pain', routing_key: 'lex.synapse.runners.pain.#' },
      { from: 'task', to: 'pain', routing_key: 'task.failed' }
    )
  end

  it 'binds the Signal and Pain message keys to their subscriptions exactly once' do
    messages = {
      Legion::Extensions::Synapse::Transport::Messages::Signal => 'evaluate',
      Legion::Extensions::Synapse::Transport::Messages::Pain   => 'pain'
    }
    messages.each do |message_class, destination|
      message = message_class.allocate
      bindings = Legion::Extensions::Synapse::Transport.additional_e_to_q.select do |binding|
        binding[:from] == message.exchange && binding[:routing_key] == message.routing_key
      end
      expect(bindings.map { |binding| binding[:to] }).to eq([destination])
    end
  end

  it 'has evaluate routing key' do
    keys = Legion::Extensions::Synapse::Transport.additional_e_to_q.map { |b| b[:routing_key] }
    expect(keys).to include('synapse.evaluate')
  end

  it 'has pain routing key' do
    keys = Legion::Extensions::Synapse::Transport.additional_e_to_q.map { |b| b[:routing_key] }
    expect(keys).to include('task.failed')
  end
end
