# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/extensions/synapse/helpers/knowledge'

require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/confidence'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Retrieve
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Helpers::Knowledge

          def retrieve_and_seed(knowledge_entries: nil, apollo_client: nil, query: settings[:knowledge][:query],
                                limit: settings[:knowledge][:retrieval_limit], **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            threshold = settings[:knowledge][:seed_confidence_threshold]
            raise ArgumentError, 'invalid extensions.synapse.knowledge.seed_confidence_threshold' unless (0.0..1.0).cover?(threshold)

            log.debug { "retrieve_and_seed source=#{knowledge_entries.nil? ? :apollo : :supplied} threshold=#{threshold} limit=#{limit}" }
            if knowledge_entries.nil?
              raise ArgumentError, 'retrieval limit must be a nonnegative integer' unless limit.is_a?(Integer) && !limit.negative?

              if limit.zero?
                log.debug('retrieve_and_seed skipped reason=zero_limit')
                return { success: true, seeded: [], count: 0 }
              end

              provider = knowledge_provider(client: apollo_client)
              unless provider
                log.warn('retrieve_and_seed skipped reason=apollo_unavailable')
                return { success: false, error: 'Apollo unavailable', seeded: [], count: 0 }
              end

              response = fetch_patterns(provider: provider, query: query, limit: limit, min_confidence: threshold)
              unless response[:success] == true && response[:entries].is_a?(Array)
                log.warn("retrieve_and_seed incomplete reason=#{response[:error] || :invalid_entries}")
                return { success: false, error: response[:error] || 'retrieval not complete', seeded: [], count: 0 }
              end

              knowledge_entries = response[:entries]
            end
            seeded = seed_patterns(knowledge_entries: knowledge_entries, threshold: threshold)

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("retrieve_and_seed seeded=#{seeded.size} duration_ms=#{elapsed}")
            { success: true, seeded: seeded, count: seeded.size }
          end

          private

          def seed_patterns(knowledge_entries:, threshold:)
            seeded = []

            knowledge_entries.each do |entry|
              pattern = eligible_pattern(entry: entry, threshold: threshold)
              next unless pattern
              next if synapse_exists?(pattern[:source_function_id], pattern[:target_function_id])

              synapse = Legion::Extensions::Synapse::Data::Model::Synapse.create(
                source_function_id: pattern[:source_function_id],
                target_function_id: pattern[:target_function_id],
                attention:          pattern[:attention],
                transform:          pattern[:transform],
                routing_strategy:   pattern[:routing_strategy] || settings[:routing_strategy],
                origin:             'seeded',
                confidence:         Legion::Extensions::Synapse::Helpers::Confidence.starting_score(origin: :seeded),
                status:             'active'
              )
              seeded << { id: synapse.id, source: pattern[:source_function_id], target: pattern[:target_function_id] }
            end
            seeded
          end

          def eligible_pattern(entry:, threshold:)
            return unless entry[:confidence] && entry[:confidence] >= threshold

            pattern = parse_pattern(entry)
            return unless pattern.is_a?(Hash)

            tagged = pattern[:format] == Legion::Extensions::Synapse::Helpers::Knowledge::PATTERN_FORMAT && pattern[:schema_version] == 1
            return unless tagged || (entry[:content_type] == 'synapse_pattern' && !pattern.key?(:format))
            return unless pattern[:source_function_id].is_a?(Integer) && pattern[:source_function_id].positive?
            return unless pattern[:target_function_id].is_a?(Integer) && pattern[:target_function_id].positive?

            pattern
          end

          def parse_pattern(entry)
            content = entry[:raw_content] || entry[:content]
            return nil unless content

            content.is_a?(String) ? Legion::JSON.load(content) : content
          rescue StandardError => e
            raise if e.is_a?(NoMethodError) || e.is_a?(ArgumentError) || e.is_a?(TypeError)

            handle_exception(e, level: :warn, operation: :parse_synapse_pattern)
            nil
          end

          def synapse_exists?(source_id, target_id)
            Legion::Extensions::Synapse::Data::Model::Synapse.where(
              source_function_id: source_id,
              target_function_id: target_id
            ).any?
          end
        end
      end
    end
  end
end
