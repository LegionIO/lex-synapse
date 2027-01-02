# frozen_string_literal: true

require 'legion/logging/helper'

require 'legion/extensions/synapse/helpers/challenge'
require 'legion/extensions/synapse/helpers/proposals'
require 'legion/extensions/synapse/helpers/confidence'
require 'legion/extensions/synapse/helpers/workflow_challenges'
require 'legion/extensions/synapse/data'
require 'legion/extensions/synapse/runners/blast_radius'
require 'legion/extensions/synapse/runners/mutate'

module Legion
  module Extensions
    module Synapse
      module Runners
        module Challenge
          # BlastRadius can inherit the host Lex mixin before Challenge is registered.
          # Make this runner callable even when the builder skips a second include.
          extend self

          include Legion::Settings::Helper
          include Legion::Logging::Helper
          include Legion::Extensions::Synapse::Runners::BlastRadius

          # Standalone clients do not load the optional Host definition DSL.
          if Legion::Extensions.const_defined?(:Definitions, false)
            extend Legion::Extensions::Definitions

            definition :pending_challenges,
                       desc: 'List pending and due deferred proposals without executing a review.',
                       mcp_exposed: false, idempotent: true,
                       inputs: { limit: { type: :integer, required: false } },
                       outputs: { success: { type: :boolean }, proposals: { type: :array }, count: { type: :integer } }
            definition :run_challenge_cycle,
                       desc:        'Review due proposals, apply accepted changes and resolve committed outcomes.',
                       mcp_exposed: false,
                       inputs:      { transformer_client: { type: :object, required: false } },
                       outputs:     { success: { type: :boolean }, challenged: { type: :integer }, deferred: { type: :integer },
                                  applied: { type: :integer }, resolved: { type: :integer } }
          end

          def pending_challenges(limit: nil, **)
            rows = pending_review_rows(limit: limit)
            { success: true, proposals: rows.map(&:values), count: rows.size }
          end

          def challenge_proposal(proposal_id:, transformer_client: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            unless settings[:challenge][:enabled] == true
              log.debug('challenge_proposal skipped reason=disabled')
              return { success: true, skipped: true }
            end

            proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal[proposal_id]
            unless proposal
              log.warn("#{__method__} rejected proposal_id=#{proposal_id} reason=not_found")
              return { success: false, error: 'proposal not found' }
            end

            challengeable = proposal.status == 'pending' && [nil, 'deferred', 'challenging'].include?(proposal.challenge_state)
            log.debug { "challenge_proposal proposal_id=#{proposal_id} eligible=#{challengeable} status=#{proposal.status}" }
            return { success: false, error: 'proposal not challengeable' } unless challengeable

            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[proposal.synapse_id]
            unless synapse
              log.warn("#{__method__} rejected proposal_id=#{proposal_id} reason=missing_synapse")
              return { success: false, error: 'synapse not found' }
            end

            if proposal.next_review_at && proposal.next_review_at > Time.now
              log.debug { "challenge_proposal waiting proposal_id=#{proposal_id} next_review_at=#{proposal.next_review_at}" }
              return { success: false, deferred: true, proposal_id: proposal.id, reason: :review_backoff }
            end

            if proposal.challenge_state == 'challenging' && proposal.review_attempts >= settings[:challenge][:review_max_attempts]
              return defer_review(proposal: proposal, reason: :review_interrupted)
            end

            impact, confidence_impact = proposal_impact(proposal: proposal, synapse: synapse)
            return { success: false, error: 'proposal already claimed' } unless claim_review(proposal: proposal, impact: impact, scale: confidence_impact)

            log.debug { "challenge_proposal proposal_id=#{proposal_id} impact=#{impact} blast_radius=#{synapse.blast_radius}" }
            required = review_required?(impact: impact, synapse: synapse)
            review = llm_challenge(proposal, synapse, transformer_client) if required && transformer_client
            result = finish_review(proposal: proposal, required: required, review: review)
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("challenge_proposal proposal_id=#{proposal_id} decision=#{result[:decision] || result[:reason]} " \
                     "score=#{result[:challenge_score]} duration_ms=#{elapsed}")
            result
          end

          def resolve_challenge_outcomes(proposal_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal[proposal_id]
            unless proposal
              log.warn("#{__method__} rejected proposal_id=#{proposal_id} reason=not_found")
              return { success: false, error: 'proposal not found' }
            end
            return { success: false, error: 'proposal not applied' } unless proposal.status == 'applied'

            window = settings[:challenge][:outcome_observation_window]
            return { success: false, error: 'outcome review disabled' } unless window.positive?

            signals = observed_outcomes(proposal: proposal, window: window)
            log.debug { "resolve_challenge_outcomes proposal_id=#{proposal_id} signals=#{signals.size} required=#{window}" }
            return { success: false, error: 'insufficient signals' } if signals.size < window

            success_rate = signals.count(true).to_f / signals.size
            proposal_succeeded = success_rate >= settings[:challenge][:outcome_success_threshold]

            resolved = grade_challenges(proposal_id: proposal.id, succeeded: proposal_succeeded)

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.info("resolve_challenge_outcomes proposal_id=#{proposal_id} resolved=#{resolved} success_rate=#{success_rate} duration_ms=#{elapsed}")
            { success: true, proposal_id: proposal_id, success_rate: success_rate, resolved: resolved }
          end

          def apply_proposal(proposal_id:, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            proposal = Legion::Extensions::Synapse::Data::Model::SynapseProposal[proposal_id]
            unless proposal
              log.warn("#{__method__} rejected proposal_id=#{proposal_id} reason=not_found")
              return { success: false, error: 'proposal not found' }
            end
            log.debug { "apply_proposal proposal_id=#{proposal_id} status=#{proposal.status}" }
            return { success: false, error: 'proposal not approved' } unless %w[approved auto_accepted].include?(proposal.status)
            return { success: false, error: 'proposal requires a concrete change' } if proposal.challenge_state == 'review_only'

            if proposal.output.nil? || proposal.output.to_s.strip.empty?
              log.warn("apply_proposal rejected proposal_id=#{proposal_id} reason=missing_output")
              return { success: false, error: 'proposal output missing' }
            end

            synapse = Legion::Extensions::Synapse::Data::Model::Synapse[proposal.synapse_id]
            unless synapse
              log.warn("#{__method__} rejected proposal_id=#{proposal_id} reason=missing_synapse")
              return { success: false, error: 'synapse not found' }
            end

            impact, = proposal_impact(proposal: proposal, synapse: synapse) if proposal.status == 'auto_accepted'
            if impact && review_required?(impact: impact, synapse: synapse)
              reviewed = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(proposal_id: proposal.id, challenger_type: 'llm',
                                                                                          verdict: %w[support challenge]).any?
              return defer_review(proposal: proposal, reason: :reviewer_unavailable) unless reviewed
            end

            mutation = mutation_for_proposal(proposal)
            return { success: false, error: "unsupported proposal_type: #{proposal.proposal_type}" } unless mutation

            outcome = apply_mutation(proposal: proposal, mutation: mutation)
            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if outcome[:success]
              log.info("apply_proposal proposal_id=#{proposal_id} version=#{outcome[:version]} duration_ms=#{elapsed}")
            else
              log.debug { "apply_proposal skipped proposal_id=#{proposal_id} reason=#{outcome[:error]} duration_ms=#{elapsed}" }
            end
            outcome
          end

          def run_challenge_cycle(transformer_client: nil, **)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            max = settings[:challenge][:max_per_cycle]
            log.debug { "run_challenge_cycle enabled=#{settings[:challenge][:enabled]} limit=#{max}" }
            return { success: true, challenged: 0, deferred: 0, applied: 0, resolved: 0 } unless settings[:challenge][:enabled] == true && max.positive?

            challenged = 0
            deferred = 0
            pending_review_rows(limit: max).each do |proposal|
              result = challenge_proposal(proposal_id: proposal.id, transformer_client: transformer_client)
              deferred += 1 if result[:deferred]
              challenged += 1 if result[:success] && !result[:skipped]
            end

            applied = 0
            Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(status: 'auto_accepted').order(Sequel.asc(:id)).limit(max).each do |proposal|
              result = apply_proposal(proposal_id: proposal.id)
              applied += 1 if result[:success]
              deferred += 1 if result[:deferred]
            end

            window = settings[:challenge][:outcome_observation_window]
            log.debug { "run_challenge_cycle challenged=#{challenged} deferred=#{deferred} applied=#{applied} outcome_window=#{window}" }
            return { success: true, challenged: challenged, deferred: deferred, applied: applied, resolved: 0 } unless window.positive?

            technical = Legion::Extensions::Synapse::Helpers::WorkflowChallenges.new.run(limit: max - challenged - deferred)
            challenged += technical[:challenged]
            resolved = resolve_ready_challenges + technical[:resolved]

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            if (challenged + deferred + applied + resolved).positive?
              log.info("run_challenge_cycle challenged=#{challenged} deferred=#{deferred} applied=#{applied} resolved=#{resolved} duration_ms=#{elapsed}")
            else
              log.debug { "run_challenge_cycle idle duration_ms=#{elapsed}" }
            end
            { success: true, challenged: challenged, deferred: deferred, applied: applied, resolved: resolved }
          end

          private

          def pending_review_rows(limit:)
            raise ArgumentError, 'limit must be a positive integer' unless limit.nil? || (limit.is_a?(Integer) && limit.positive?)

            pending = due_reviews(now: Time.now).order(Sequel.case({ { challenge_state: nil } => 0 }, 1), Sequel.asc(:id))
            rows = limit ? pending.limit(limit).all : pending.all
            log.debug { "pending_challenges due=#{rows.size}" }
            rows
          end

          def due_reviews(now:)
            # Older interrupted claims have no deadline. Allow one full review
            # interval before recovering them.
            timeout = settings[:challenge][:review_timeout_seconds]
            unless timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
              raise ArgumentError,
                    'review_timeout_seconds must be positive'
            end

            due = Sequel.|({ next_review_at: nil }, Sequel[:next_review_at] <= now)
            available = Sequel.|({ challenge_state: nil }, { challenge_state: 'deferred' })
            interrupted = Sequel.&({ challenge_state: 'challenging' },
                                   Sequel.|(Sequel.~(next_review_at: nil), Sequel[:created_at] < now - timeout))
            Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(status: 'pending').where(due).where(Sequel.|(available, interrupted))
          end

          def claim_review(proposal:, impact:, scale:)
            attempt = proposal.review_attempts + 1
            now = Time.now
            pending = due_reviews(now: now).where(id: proposal.id, challenge_state: proposal.challenge_state, review_attempts: proposal.review_attempts)
            deadline = now + settings[:challenge][:review_timeout_seconds]
            changed = pending.update(challenge_state: 'challenging', review_attempts: attempt, next_review_at: deadline,
                                     impact_score: impact, estimated_confidence_impact: scale)
            return false if changed.zero?

            proposal.refresh
            proposal.status == 'pending' && proposal.challenge_state == 'challenging' && proposal.review_attempts == attempt
          end

          def finish_review(proposal:, required:, review:)
            # The provider has returned. Claim this exact attempt before saving
            # any votes so an operator decision or newer attempt always wins.
            proposal.db.transaction do
              owner = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal.id, status: 'pending', challenge_state: 'challenging',
                                                                                      review_attempts: proposal.review_attempts)
              next { success: false, reason: :superseded, proposal_id: proposal.id } if owner.update(next_review_at: nil).zero?

              if required
                next defer_review(proposal: proposal, reason: :reviewer_unavailable) unless review

                review.save
                next defer_review(proposal: proposal, reason: :review_incomplete) if review.verdict == 'abstain'
              end
              conflict_check(proposal)
              aggregate_challenges(proposal)
            end
          end

          def resolve_ready_challenges
            pending = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(outcome: nil).exclude(verdict: 'abstain').select(:proposal_id)
            applied = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(status: 'applied', id: pending)
            applied.select_map(:id).count do |id|
              resolve_challenge_outcomes(proposal_id: id)[:resolved].to_i.positive?
            end
          end

          def observed_outcomes(proposal:, window:)
            # Compare in the database so legacy second-precision timestamps
            # retain their original representation on SQLite.
            cutoff = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal.id)
                                                                              .select(Sequel.function(:coalesce, :reviewed_at, :created_at))
            signals = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: proposal.synapse_id).where { created_at >= cutoff }
            # A replacement or reversion ends this proposal's observation
            # window. Its pending deliveries may still finish later.
            replacement = Legion::Extensions::Synapse::Data::Model::SynapseMutation.where(synapse_id: proposal.synapse_id)
                                                                                   .where { created_at > cutoff }
            if replacement.any?
              boundary = replacement.select(Sequel.function(:min, Sequel[:synapse_mutations][:created_at]))
              signals = signals.where(Sequel[:synapse_signals][:created_at] < boundary)
            end
            # A filter rejection has no transform verdict. A dispatched task
            # must finish before it can earn credit for a routing decision.
            completed = { downstream_outcome: Legion::Extensions::Synapse::Helpers::Confidence::VALID_OUTCOMES }
            evaluated = { passed_attention: true, task_id: nil }
            evaluated[:transform_success] = false if proposal.synapse.relationship_id
            evidence = signals.where(Sequel.|(completed, evaluated)).order(:id).limit(window)
            evidence.select_map(%i[downstream_outcome transform_success]).map do |outcome, success|
              outcome.nil? ? success : outcome == 'success'
            end
          end

          def grade_challenges(proposal_id:, succeeded:)
            model = Legion::Extensions::Synapse::Data::Model::SynapseChallenge
            pending = model.where(proposal_id: proposal_id, outcome: nil).exclude(verdict: 'abstain')
            pending.all.sum do |challenge|
              correct = (challenge.verdict == 'support') == succeeded
              adjustment = settings[:challenge][correct ? :challenger_correct_adjustment : :challenger_incorrect_adjustment]
              confidence = (challenge.challenger_confidence + adjustment).clamp(0.0, 1.0)
              pending.where(id: challenge.id).update(outcome: correct ? 'correct' : 'incorrect',
                                                     challenger_confidence: confidence, resolved_at: Time.now)
            end
          end

          def apply_mutation(proposal:, mutation:)
            proposal.db.transaction do
              claimed = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal.id, status: proposal.status)
                                                                                 .update(status: 'applied')
              next { success: false, error: 'proposal already claimed' } if claimed.zero?

              result = Legion::Extensions::Synapse::Runners::Mutate.mutate(
                synapse_id: proposal.synapse_id, mutation_type: mutation[:mutation_type],
                changes: mutation[:changes], trigger: 'gaia'
              )
              # An operator can install a relationship rule after an
              # automatic proposal was approved. Preserve it for inspection.
              if result[:reason] == :relationship_rule
                status = proposal.status == 'auto_accepted' ? 'pending' : proposal.status
                Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal.id).update(status: status, challenge_state: 'review_only')
                next result.merge(proposal_id: proposal.id, status: status)
              end
              raise Sequel::Error, result[:error] unless result[:success]

              Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(id: proposal.id).update(
                reviewed_at: Legion::Extensions::Synapse::Data::Model::SynapseProposal.instant(value: Time.now)
              )
              result.merge(proposal_id: proposal.id, status: 'applied', decision: 'applied')
            end
          end

          def review_required?(impact:, synapse:)
            Legion::Extensions::Synapse::Helpers::Challenge.above_impact_threshold?(impact_score: impact) ||
              requires_llm_review?(synapse.blast_radius.to_s)
          end

          def defer_review(proposal:, reason:)
            attempts = proposal.challenge_state == 'challenging' ? proposal.review_attempts : proposal.review_attempts + 1
            expired = attempts >= settings[:challenge][:review_max_attempts]
            delay = [settings[:challenge][:review_retry_seconds] * (2**(attempts - 1)), settings[:challenge][:review_max_retry_seconds]].min
            due = expired ? nil : Time.now + delay
            owner = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
              id: proposal.id, status: proposal.status, challenge_state: proposal.challenge_state, review_attempts: proposal.review_attempts
            )
            changed = owner.update(status: expired ? 'expired' : 'pending', challenge_state: 'deferred', challenge_score: nil,
                                   review_attempts: attempts, next_review_at: due)
            return { success: false, reason: :superseded, proposal_id: proposal.id } if changed.zero?

            log.warn("challenge_proposal proposal_id=#{proposal.id} decision=#{expired ? :expired : :deferred} " \
                     "reason=#{reason} attempts=#{attempts} next_review_at=#{due}")
            { success: false, deferred: !expired, expired: expired, proposal_id: proposal.id,
              decision: expired ? 'expired' : 'deferred', reason: reason }
          end

          def mutation_for_proposal(proposal)
            case proposal.proposal_type
            when 'llm_transform', 'transform_mutation'
              { mutation_type: 'transform_adjusted', changes: { transform: proposal.output } }
            when 'attention_mutation'
              { mutation_type: 'attention_adjusted', changes: { attention: proposal.output } }
            when 'route_change'
              { mutation_type: 'route_changed', changes: { routing_strategy: proposal.output } }
            end
          end

          def conflict_check(proposal)
            conflicts = Legion::Extensions::Synapse::Data::Model::SynapseProposal.where(
              synapse_id:    proposal.synapse_id,
              proposal_type: proposal.proposal_type,
              status:        'pending'
            ).exclude(id: proposal.id).where(Sequel.|({ challenge_state: nil }, Sequel.~(challenge_state: 'review_only')))

            if conflicts.any?
              Legion::Extensions::Synapse::Data::Model::SynapseChallenge.create(
                proposal_id: proposal.id, challenger_type: 'conflict',
                verdict: 'challenge',
                reasoning: "#{conflicts.count} conflicting #{proposal.proposal_type} proposal(s) pending on same synapse",
                challenger_confidence: settings[:challenge][:challenger_starting_confidence]
              )
            else
              Legion::Extensions::Synapse::Data::Model::SynapseChallenge.create(
                proposal_id: proposal.id, challenger_type: 'conflict',
                verdict: 'support', reasoning: 'no conflicting proposals',
                challenger_confidence: settings[:challenge][:challenger_starting_confidence]
              )
            end
          end

          def llm_challenge(proposal, synapse, transformer_client)
            started = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond)
            prompt = build_challenge_prompt(proposal, synapse)
            engine_options = settings[:challenge][:llm_engine_options]

            log.unknown('action=gaia_llm_call source=lex-synapse operation=llm_challenge api=transform ' \
                        "input_bytes=#{prompt.bytesize} synapse_id=#{synapse.id} proposal_id=#{proposal.id}")
            result = transformer_client.transform(
              transformation: prompt, payload: {}, engine: :llm, engine_options: engine_options
            )

            verdict, reasoning = parse_llm_verdict(result[:success] ? result[:result] : nil)

            elapsed = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :float_millisecond) - started).round(3)
            log.debug { "challenge review proposal_id=#{proposal.id} verdict=#{verdict} duration_ms=#{elapsed}" }
            llm_confidence = rolling_llm_confidence
            Legion::Extensions::Synapse::Data::Model::SynapseChallenge.new(
              proposal_id: proposal.id, challenger_type: 'llm',
              verdict: verdict, reasoning: reasoning,
              challenger_confidence: llm_confidence
            )
          rescue StandardError => e
            raise if e.is_a?(NameError) || e.is_a?(ArgumentError) || e.is_a?(TypeError) || e.is_a?(Sequel::Error)

            handle_exception(e, level: :warn, operation: :challenge_llm, proposal_id: proposal.id)
            Legion::Extensions::Synapse::Data::Model::SynapseChallenge.new(
              proposal_id: proposal.id, challenger_type: 'llm',
              verdict: 'abstain', reasoning: "LLM error: #{e.message}",
              challenger_confidence: settings[:challenge][:challenger_starting_confidence]
            )
          end

          def aggregate_challenges(proposal)
            challenges = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(proposal_id: proposal.id)
                                                                                   .exclude(verdict: 'abstain').all

            if challenges.empty?
              proposal.update(status: 'auto_accepted', challenge_state: 'challenged', challenge_score: 0.0)
              return { success: true, challenge_score: 0.0, decision: 'auto_accepted' }
            end

            support_weight = challenges.select { |c| c.verdict == 'support' }.sum(&:challenger_confidence)
            challenge_weight = challenges.select { |c| c.verdict == 'challenge' }.sum(&:challenger_confidence)
            total = support_weight + challenge_weight

            score = total.zero? ? 0.5 : support_weight / total

            decision = if score >= settings[:challenge][:auto_accept_threshold]
                         proposal.update(status: 'auto_accepted', challenge_state: 'challenged', challenge_score: score)
                         'auto_accepted'
                       elsif score <= settings[:challenge][:auto_reject_threshold]
                         proposal.update(status: 'auto_rejected', challenge_state: 'challenged', challenge_score: score)
                         'auto_rejected'
                       else
                         proposal.update(challenge_state: 'challenged', challenge_score: score)
                         'challenged'
                       end

            { success: true, challenge_score: score, decision: decision }
          end

          def proposal_impact(proposal:, synapse:)
            challenge = settings[:challenge]
            weights = challenge[:impact_weights]
            type = proposal.proposal_type
            key = Legion::Extensions::Synapse::Helpers::Proposals::VALID_PROPOSAL_TYPES.include?(type) ? type.to_sym : :unknown
            multiplier = blast_multiplier_for(synapse.blast_radius)
            limits = [multiplier, challenge[:minimum_baseline_throughput], challenge[:maximum_throughput_factor], challenge[:confidence_impact_scale]]
            unless (0.0..1.0).cover?(weights[key]) && limits.all? { |value| value.is_a?(Numeric) && value.real? && value.finite? && !value.negative? }
              raise ArgumentError, 'invalid extensions.synapse challenge weight, multiplier or throughput setting'
            end

            weighted = weights[key] * multiplier
            recent_signals = Legion::Extensions::Synapse::Data::Model::SynapseSignal.where(synapse_id: synapse.id).count
            baseline = [synapse.baseline_throughput, challenge[:minimum_baseline_throughput]].max
            maximum = challenge[:maximum_throughput_factor]
            throughput_factor = if recent_signals.zero?
                                  0.0
                                elsif baseline.positive?
                                  [recent_signals.to_f / baseline, maximum].min
                                else
                                  maximum
                                end
            impact = (weighted * synapse.confidence * throughput_factor).clamp(0.0, 1.0)
            confidence_impact = (weighted * challenge[:confidence_impact_scale]).clamp(0.0, 1.0)
            [impact, confidence_impact]
          end

          def build_challenge_prompt(proposal, synapse)
            "Evaluate this proposed change to a cognitive routing synapse.\n\n" \
              "Synapse confidence: #{synapse.confidence}\n" \
              "Proposal type: #{proposal.proposal_type}\n" \
              "Rationale: #{proposal.rationale}\n" \
              "Proposed inputs: #{proposal.inputs}\n" \
              "Proposed output: #{proposal.output}\n\n" \
              'Is this change sound? Respond with a JSON object containing "verdict" ("support", "challenge", or "abstain") ' \
              'and "reasoning" (one sentence explanation).'
          end

          def parse_llm_verdict(response)
            limit = settings[:challenge][:reasoning_limit]
            if response.is_a?(Hash)
              verdict = response[:verdict].to_s.downcase
              verdict = 'abstain' unless Legion::Extensions::Synapse::Helpers::Challenge::VALID_VERDICTS.include?(verdict)
              return [verdict, response[:reasoning].to_s.slice(0, limit)]
            end
            return ['abstain', 'no LLM response'] unless response.is_a?(String)

            text = response.to_s.strip
            verdict = if text.match?(/VERDICT:\s*SUPPORT/i)
                        'support'
                      elsif text.match?(/VERDICT:\s*CHALLENGE/i)
                        'challenge'
                      else
                        'abstain'
                      end

            reasoning_match = text.match(/REASONING:\s*(.+)/i)
            reasoning = (reasoning_match ? reasoning_match[1].strip : text).slice(0, limit)

            [verdict, reasoning]
          end

          def rolling_llm_confidence
            limit = settings[:challenge][:challenger_history_limit]
            return settings[:challenge][:challenger_starting_confidence] unless limit.positive?

            recent = Legion::Extensions::Synapse::Data::Model::SynapseChallenge.where(challenger_type: 'llm')
                                                                               .exclude(outcome: nil)
                                                                               .order(Sequel.desc(:id)).limit(limit).all
            return settings[:challenge][:challenger_starting_confidence] if recent.empty?

            recent.sum(&:challenger_confidence).to_f / recent.size
          end
        end
      end
    end
  end
end
