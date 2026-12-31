# lex-synapse

Synapse wraps explicit Tasker relationships with observation, routing confidence, failure handling and proposal review. GAIA consumes the reports and can score feedback locally. The [README](README.md) describes configuration and integration boundaries.

## Architecture

- `Legion::Extensions::Synapse::Client` includes the runners. Its `evaluate` method uses the conditioner and transformer supplied at construction unless the caller overrides them.
- `Legion::Extensions::Synapse::Actor` contains the Evaluate and Pain subscriptions and the Crystallize, Homeostasis, Decay, Propose, Challenge and BlastRadius timers. The host generates subscriptions for the other job runners.
- The host and catalog address the same queues using the `lex.synapse` and `synapse` exchanges. Signal and Pain use the shared `task` exchange. Only `report`, `gaia_summary` and `gaia_reflection` are deferred model tools.
- The five models in `Legion::Extensions::Synapse::Data::Model` cover routes, mutations, signals, proposals and challenges. Keep existing [migrations](lib/legion/extensions/synapse/data/migrations) intact. Tests use in-memory SQLite.
- The [settings loader](lib/legion/extensions/synapse/settings.rb) registers defaults under `extensions.synapse`. It also serves standalone confidence scoring before a database connects.

## Runner and client operations

`evaluate(synapse_id:, payload: {}, conditioner_client: nil, transformer_client: nil, **)` checks attention, applies a permitted transform and records the signal. Keep the original permission tier while the evaluation is running.

| Area | Callable signature | Behavior |
|---|---|---|
| Pain | `handle_pain(synapse_id:, task_id: nil, signal_id: nil, **)` | Correlate by signal or unique task ID. Omitting both records a manual failure. |
| Crystallize | `crystallize(signal_pairs: nil, threshold: 20, **)` | Sample completed child tasks when pairs are omitted. An empty array disables discovery. |
| Mutate | `mutate(synapse_id:, mutation_type:, changes:, trigger:, **)` | Writes routing state and mutation history transactionally |
| Revert | `revert(synapse_id:, to_version: nil, mutation_id: nil, trigger: 'pain', **)` | Restores the selected mutation's before-state and records a new history entry |
| Report | `report(synapse_id:, **)` | Reports evaluation counts separately from completed downstream outcomes |
| Dream | `dream_replay(synapse_id: nil, **)` | Inspect mutation history. No payloads are executed. |
| Dream | `dream_simulate(synapse_id:, mutation_type:, changes:, **)` | Estimate the effect of one success on a copy of the routing state. |
| GAIA | `gaia_summary(**)`, `gaia_reflection(**)` | Returns aggregate health and recent mutation summaries for a caller to consume |
| Promote | `promote(synapse_id: nil, apollo_client: nil, publish: true, **)` | Publish eligible patterns through Apollo. Use `publish: false` for preview. |
| Retrieve | `retrieve_and_seed(knowledge_entries: nil, apollo_client: nil, **)` | Import supplied entries or retrieve candidates from Apollo when omitted. |
| Propose | `propose_reactive(synapse:, payload:, signal_id:, attention_result:, transform_result:, transformer_client: nil, **)` | Generates proposals from supplied evaluation evidence |
| Propose | `propose_proactive(**)` | Analyzes stored signals for eligible active synapses |
| Client review | `proposals(synapse_id:, status: nil, **)`, `review_proposal(proposal_id:, status:, **)` | Lists proposals or records an explicit review status |
| Challenge | `challenge_proposal(proposal_id:, transformer_client: @transformer_client, **)` | The client uses its injected reviewer. The runner defaults to nil. |
| Challenge | `run_challenge_cycle(transformer_client: @transformer_client, **)` | Review proposals, apply auto-accepted changes and resolve outcomes with the supplied reviewer. |
| Challenge | `apply_proposal(proposal_id:, **)`, `resolve_challenge_outcomes(proposal_id:, **)` | Applies approved/auto-accepted proposals or resolves their challenger outcomes |
| Challenge queries | `pending_challenges(**)`, `challenges(proposal_id:, **)`, `challenger_stats(**)` | Returns pending/deferred work, review records, or resolved challenger statistics |
| Blast radius | `compute(**)`, `blast_tier(synapse_id:, **)` | Recomputes graph-derived blast tiers or returns one stored tier |

## Default thresholds

| Parameter | Value |
|-----------|-------|
| Explicit starting confidence | 0.7 |
| Emergent starting confidence | 0.3 |
| Seeded starting confidence | 0.5 |
| Success adjustment | +0.02 |
| Failure adjustment | -0.05 |
| Validation failure adjustment | -0.03 |
| Consecutive success bonus (>50) | +0.05 |
| Idle decay rate | 0.998 multiplier per idle hour |
| Auto-revert threshold | 3 consecutive failures |
| Spike multiplier | 3x baseline for 60s |
| Drought threshold | 0 throughput for 10x avg interval |
| Crystallize threshold | 20 matching completed edges |

## Default Autonomy Ranges

| Confidence | Mode | Capabilities |
|------------|------|-------------|
| 0.0 <= confidence < 0.3 | OBSERVE | Log, pass through unchanged |
| 0.3 <= confidence < 0.6 | FILTER | Suppress signals |
| 0.6 <= confidence < 0.8 | TRANSFORM | Filter + transform within schemas |
| 0.8 <= confidence <= 1.0 | AUTONOMOUS | Self-modify rules via proposals, infer transforms |

## Failure handling and proposal review

- Correlate each evaluation to its destination task with `Legion::Extensions::Synapse::Integration.attach_task`. A repeated outcome cannot earn a second reward or penalty. Live task-chain dispatch needs the [Tasker integration](https://github.com/LegionIO/lex-synapse/issues/18).
- By default, three consecutive failures trigger `revert`. It restores the mutation's `before_state` and live version, marks the original mutation reverted and appends a uniquely versioned history row.
- `extensions.synapse.proposals` controls generation. `run_challenge_cycle` applies auto-accepted changes. Explicit approvals are applied through `apply_proposal`.
- Under `extensions.synapse.challenge`, impact of at least 0.3 requires a completed model review by default. HIGH and CRITICAL blast radii always require review for automatic application. Missing or incomplete reviews defer the proposal. The default retry delay starts at 300 seconds, caps at 3600 seconds and expires after three incomplete attempts.
- Weighted support of at least 0.85 defaults to automatic acceptance. Support at or below 0.15 defaults to rejection. New proposals take priority over due retries.

## GAIA and Apollo

- `Legion::Extensions::Synapse::Helpers::Confidence.reported_benefit(reports:)` scores distinct human feedback linked to verified work. The latest direct rejection still applies if the scoring window shrinks. This helper has no remote tool or subscription.
- `extensions.synapse.knowledge` controls promotion and seeding. Only confirmed ingestion counts as published. An asynchronous submission remains in `submitted` until confirmed.
- `analyze_routing` is a private proposal stub. Use `compute` for blast-radius analysis.
