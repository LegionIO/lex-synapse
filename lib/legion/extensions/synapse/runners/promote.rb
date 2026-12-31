# frozen_string_literal: true

require 'digest'
require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/helpers/knowledge'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Promote
          include Legion::Extensions::Synapse::Helpers::Knowledge

          def promote(synapse_id: nil, apollo_client: nil, publish: settings[:knowledge][:publish], **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            candidates = find_promotable(synapse_id: synapse_id)
            entries = candidates.map { |synapse| build_knowledge_entry(synapse) }
            result = { success: true, candidates: entries, candidate_count: entries.size, promoted: [], submitted: [], errors: [] }
            log.debug { "promote candidates=#{entries.size} publish=#{publish}" }
            if publish == true && !entries.empty?
              provider = knowledge_provider(client: apollo_client)
              unless provider
                log.warn("promote skipped candidates=#{entries.size} reason=apollo_unavailable")
                return result.merge(success: false, count: 0, error: 'Apollo unavailable')
              end

              entries.each do |entry|
                response = publish_pattern(provider: provider, entry: entry)
                if response[:success] != true
                  result[:errors] << { synapse_id: entry[:synapse_id], error: response[:error] || 'publication not confirmed' }
                elsif response[:mode].to_s == 'async'
                  result[:submitted] << entry
                elsif response[:entry_id] || response[:id] || response[:mode].to_s == 'deduplicated'
                  result[:promoted] << entry
                else
                  result[:errors] << { synapse_id: entry[:synapse_id], error: 'publication not confirmed' }
                end
              end
            end
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            errors = result[:errors].size
            promoted = result[:promoted].size
            log.warn("promote unconfirmed count=#{errors}") if errors.positive?
            log.info("promote publish=#{publish} candidates=#{entries.size} promoted=#{promoted} " \
                     "submitted=#{result[:submitted].size} errors=#{errors} duration_ms=#{elapsed}")
            result.merge(success: errors.zero?, count: promoted)
          end

          private

          def find_promotable(synapse_id:)
            knowledge = settings[:knowledge]
            threshold = knowledge[:promotion_confidence_threshold]
            hours = knowledge[:stability_hours]
            unless (0.0..1.0).cover?(threshold) && hours.is_a?(Numeric) && hours.real? && hours.finite? && !hours.negative?
              raise ArgumentError, 'invalid extensions.synapse.knowledge promotion confidence or stability period'
            end

            cutoff = Time.now - (hours * 3600)
            candidates = Legion::Extensions::Synapse::Data::Model::Synapse.where(status: 'active')
                                                                          .where { (confidence >= threshold) & (created_at <= cutoff) }
            candidates = candidates.where(id: synapse_id) if synapse_id
            recent = Legion::Extensions::Synapse::Data::Model::SynapseMutation.where { created_at > cutoff }.select(:synapse_id)
            candidates.exclude(id: recent).all
          end

          def build_knowledge_entry(synapse)
            pattern = {
              format:             Legion::Extensions::Synapse::Helpers::Knowledge::PATTERN_FORMAT,
              schema_version:     1,
              source_function_id: synapse.source_function_id,
              target_function_id: synapse.target_function_id,
              attention:          synapse.attention,
              transform:          synapse.transform,
              routing_strategy:   synapse.routing_strategy,
              confidence:         synapse.confidence,
              origin:             synapse.origin,
              version:            synapse.version
            }
            # Apollo normalizes content case for deduplication. Keep case-sensitive
            # template changes distinct through a stable lowercase digest in the body.
            pattern[:fingerprint] = Digest::SHA256.hexdigest(Legion::JSON.dump(pattern))
            {
              content_type: 'synapse_pattern',
              content:      Legion::JSON.dump(pattern),
              tags:         ['synapse', "origin:#{synapse.origin}", "route:#{synapse.routing_strategy}"],
              source_agent: 'lex-synapse',
              synapse_id:   synapse.id
            }
          end
        end
      end
    end
  end
end
