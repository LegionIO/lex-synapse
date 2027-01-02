# Changelog

## [0.4.71] - 2027-01-02
### Fixed
- Include a newly claimed review observation in the current read window on its first delivery, without changing its timestamp or adding another signal.
- Validate Executive's complete ready/verify receipt while preserving exact committed parent-to-child arguments and the supported historical ready shape. Unknown or contradictory receipt fields remain unverified.
### Added
- Accept an explicit workflow-owner scope kind for future GAIA review installs and previews, preserving retained options and exposing the existing installed scope through owner status/history. Historical absence remains unknown.

## [0.4.70] - 2027-01-02
### Changed
- Keep challenge selection and blast-radius review policy in the existing Challenge helper. Runner discovery contains only jobs, with no new private implementation methods, while standalone Client scalar and proposal queries retain their supported interfaces.

## [0.4.69] - 2027-01-02
### Fixed
- Return explicit job results for blast-tier queries and challenge cycles, with pending proposal data under a named collection. Keep standalone Client tier and proposal queries compatible and hide blast-radius implementation helpers from job discovery.
- Handle invalid legacy GAIA review option combinations through the owner's native CLI formatter and failure exit before shared Data connects or workflow policy runs.

## [0.4.68] - 2027-01-02
### Fixed
- Require an existing bound observation's task to have committed the matching outcome before scoring an event. Premature or contradictory notifications retain the pending signal for bounded recovery without awarding credit or a penalty.

## [0.4.67] - 2027-01-01
### Fixed
- Make global Synapse observation and crystallize defaults explicitly enabled. An explicit `extensions.synapse.crystallize.enabled: false` now suppresses crystallize enrollment, recovery and emergent-route creation while preserving existing graph controls.

## [0.4.66] - 2027-01-01
### Fixed
- Clear only a receipt-verified stale observer binding after the native Loader has already restored the exact legacy review row and inactive empty chain. The owner restore command requires the exact install receipt and restored revision, is dry-run capable and idempotent, and never changes the graph or relationship row.

## [0.4.65] - 2027-01-01
### Added
- Persist and return the complete actual Loader install receipt, including `adopted_before`, from the Synapse owner enable/history result for future reversible workflow conversions. Historical routes without an owner-captured receipt remain unavailable rather than reconstructed.

## [0.4.64] - 2027-01-01
### Fixed
- Expose the Synapse-owned GAIA review workflow as first-class status, history, enable and disable Thor subcommands, preserving the legacy `gaia-review` method and its dry-run conversion controls after Host extraction.

## [0.4.63] - 2027-01-01
### Added
- Provide the legacy `legion/workflow/gaia_review` require from the Synapse owner after Host command extraction, without replacing a live Host definition.

## [0.4.62] - 2027-01-01
### Fixed
- Require the published legion-data task idempotency API used to verify native observed children, so unsupported older Data releases cannot load the observer path.

## [0.4.61] - 2027-01-01
### Added
- Transfer the GAIA workflow review command to Synapse's host CLI registration. Keep the legacy Host command binding dormant until coordinated extraction; status, history and dry-run read shared Data without writes, while explicit enable and disable use the native Loader and writable shared Data.

## [0.4.60] - 2027-01-01
### Fixed
- Rotate each worker's bounded missing-observation scan through a fixed task boundary so older unavailable evidence cannot starve later work. Revisit held rows on the next pass and reset read progress when the Data connection changes, without persisting a checkpoint or changing outcome eligibility.

## [0.4.59] - 2027-01-01
### Added
- Add a nullable observation binding for future coordinated conversion, retaining the native Loader definition digest separately from its stored graph revision. Legacy routes remain unbound.
- Preview existing relationship conversions without graph or enrollment writes. Preserve their IDs, declared and mutation-proven rules, scope and cutoff; report unsupported native adoption instead of creating a replacement.
- Observe genuine bound tasks through the existing listener and bounded recovery. Preserve existing signals and attachments, validate saved native attempts and child keys, and leave ambiguous legacy overlap unassessed without adding locks, transaction modes or retries.
- Add the owned review policy using normal native workflow operations and actual committed receipts. Standalone clients retain their existing behavior without a runtime `legionio` dependency.

## [0.4.58] - 2026-12-31
### Fixed
- Restore the framework's extension-local model namespace, `Legion::Extensions::Synapse::Data::Model`, and remove the custom model namespace selector. Update Synapse callers and associations together while preserving the existing tables, IDs, migrations and operation interfaces.
- Direct Ruby model references must use the extension-local constants instead of `Legion::Data::Model::Synapse::*`; no aliases retain the former names.

## [0.4.57] - 2026-12-31
### Fixed
- Bound each workflow forecast scan to its initial signal ID boundary. Concurrent arrivals remain eligible for the next pass without extending the current scan.
- Compile the SQLite test dependency from source only on preview Ruby 4.1 to avoid an incompatible precompiled extension ABI.

## [0.4.56] - 2026-12-26
### Fixed
- Return plain proposal and workflow forecast data across runner and helper boundaries instead of live Sequel records.
- Require named relationship and workflow lineage inputs, keep review definitions synchronized, and preserve skipped review metadata.
- Prevent stale recovery and forecast candidates from starving later work, preserve cleared relationship declarations, and keep PostgreSQL mutation/review timestamps on the signal time basis.
- Remove the dead transform schema key and guard technical canary routing on the task model.

## [0.4.55] - 2026-12-24
### Fixed
- Reserve a linked merge for an issue only after recording a forecast. An opening that never received a question can no longer divert the merge from another issue forecast or the next general measurement. Preserve existing grades and reservations when replaying history.

## [0.4.54] - 2026-12-24
### Fixed
- Grade a shared future delivery once when late children create overlapping workflow forecasts. The later question owns that result. An earlier question can still use a separate answer that was already known to the later one.

## [0.4.53] - 2026-12-24
### Fixed
- Enforce registered Tasker conditions and transformations at every confidence level. A low score no longer drops required arguments or bypasses an explicit condition.
- Keep a declared rule authoritative when a learned rule conflicts. Retain conflicting proposals for review without applying a mutation or recording a new route version.

## [0.4.52] - 2026-12-24
### Fixed
- Preserve the prediction and the verified delivery that graded it in `Client#workflow_reviews`. A correct forecast of failure still identifies a failed task after a later recovery.
- Exclude tasks and parents that already exist when a new forecast is made. Keep missing, conflicting or withdrawn observations out of the result. Reading older votes leaves stored grades and confidence unchanged.

## [0.4.51] - 2026-12-24
### Fixed
- Preserve the observation time of a PostgreSQL signal across workers in different time zones. Use the same instant for review history, reporting and activity windows.
- Count only complete idle hours through the earlier of application and database time. Keep a future checkpoint intact and defer a checkpoint that would lose its offset during the repeated fall hour. Read the latest signal with each active route in one query.

## [0.4.50] - 2026-12-24
### Fixed
- Verify the committed ready-goal report before crediting delivery. Hold missing or inconsistent results without blocking the next recovery. A later matching failure can settle a held review once.
- Check the original review before attaching a prediction and grade to a workflow finding. Preserve independent recovery evidence if the issuing review is withdrawn or no longer matches.

## [0.4.49] - 2026-12-24
### Fixed
- Measure spike duration from the first consecutive elevated sample on each active route and version. A single burst no longer satisfies a positive duration, and sustained rates can qualify beyond one counting window.
- Count silence across overlapping empty windows against the rate at the first empty sample, so sparse routes can reach their drought threshold while the stored moving average continues to decay.

## [0.4.48] - 2026-12-24
### Fixed
- Keep GitHub closure facts and prior grades visible while requiring screened origin at both ends for independent use. An intervening unverified change cannot settle a pending forecast.
- Withhold confidence updates and workflow challenges for unverified observations. Recheck all members of a GitHub failure or recovery episode before marking it eligible, including older failures outside the displayed citations.
- Accept an exact legacy pair only while the optional GitHub reader confirms its local receipt. Preserve the original signal, check results and vote across expiry, repeated reads and restart.
- Stop two pending reference forecasts from claiming the same later delivery when their earlier receipts expire and return in different orders.
- Recognize the exact older JSON encoding of a GitHub scope when reading historical closures. Preserve the original signal and vote without admitting the same event again or making it eligible for independent use.

## [0.4.47] - 2026-12-24
### Fixed
- Allow PostgreSQL signal inserts during issue reviews. Leave questions and grades on a busy route for the next Challenge cycle without recording a partial decision.

## [0.4.46] - 2026-12-24
### Fixed
- Respect the active host role and Synapse settings before evaluating a relationship or crediting a task. Reject stale model bindings during a database change and keep an already correlated signal pending until its owner is available.

## [0.4.45] - 2026-12-24
### Added
- Record review-only questions about independent issue resolutions on an enrolled GitHub → Eval route. The existing Challenge timer reserves evidence before the next change and grades the result once.
- Read scoped evidence through `Client#issue_reviews`. Keep historical comparisons separate from predictions about future merges. Reopened issues withdraw the earlier reference.
- Rotate repositories within the existing proposal budget. Use a bounded scan of 512 recent deliveries by default, retain intake order for grading and show the most recent source changes first.

### Fixed
- Continue reviewing distinct open issues after a burst of deliveries. Keep only the latest revision of each issue and exclude merges observed before the question.

## [0.4.44] - 2026-12-24
### Added
- Measure the explicitly enrolled GitHub change evaluation route through Tasker. Keep one decision per tenant, repository and source revision across polls and restarts.
- Keep the target and evaluation rule fixed. Match each result against the committed source, dispatched arguments and required checks. Open issues and unverified deliveries earn no credit or penalty.
- Include `repository` on technical workflow findings. Only a later independently evaluated change in the same repository can grade a prediction or close a streak. Ordinary workflows retain their existing rules.

## [0.4.43] - 2026-12-23
### Added
- Inspect one installed relationship with `Client#relationship_status` and opt it in with `Client#enroll_relationship`. Both verify the active catalog and existing route. Repeated enrollment preserves confidence, history and operator decisions.
- Accept a verified Executive ready task through Tasker at `GaiaReport#review_workflow`. This job stays out of MCP. The result cites repeated delivery failures and the first confirmed recovery on each affected route.
- Read completed, validated reports with `Client#workflow_reviews`. The Challenge timer saves one review-only prediction per failure streak and grades it once from the next independent delivery. These predictions cannot modify a route.
- Request `include_reviews: true` to distinguish an idle completed review from a missing job. Return bounded task IDs, counts and the recorded challenge verdict for findings.
- Configure review sampling, recency, failure thresholds, finding limits and citation limits under `extensions.synapse.workflow_review`. Enabling the feature still requires explicit installation of the review relationship.

### Fixed
- Preserve exact confidence thresholds when applying decimal adjustments. Two 0.05 penalties from 0.70 keep the transform enabled at 0.60.
- Exclude stale route versions, cancelled deliveries and review tasks from technical evidence. Recheck the committed parent receipt before dispatch, measurement and reuse.
- Decline enrolled evaluations when Tasker reports a parent tenant mismatch. This prevents both stray signals and reuse of an existing decision for the wrong tenant.
- Honor a disabled Synapse extension on already loaded clients before admitting, measuring, reading or grading workflow reviews.
- Keep delayed checks from an earlier activation or disabled period from starting a review after re-enabling. Preserve previously completed reviews and grades across restarts.
- Retain the last observed signal ID when deliveries arrive while a review waits in the queue. A later success closes the current check without removing the verified earlier run from history.
- Require `legion-data` 1.6.25 or newer for the relationship engine column added by migration 071.

## [0.4.42] - 2026-12-23
### Added
- Enroll selected active relationships from `extensions.synapse.crystallize.relationship_ids`. The default is empty. The existing helper also accepts named Data relationships and legacy hashes.
- Migration 013 adds nullable evaluation keys and decision receipts to signals. Tasker can reuse each accepted or declined result after a retry or restart. A unique index separates result positions and preserves all existing unkeyed history.
- Reconcile missed destination events from matching terminal task rows during Crystallize. `crystallize.outcome_recovery_limit` defaults to 50. Zero disables this check.
- Include bounded workflow outcomes and pending reviews in `gaia_reflection`. Record a review request when downstream delivery degrades even though transformation succeeds.
- Emit a purple `gaia_llm_call` log entry before each explicit LLM transform, reactive proposal or model review request. Include operation names and input sizes without prompt or payload contents.
- Trace routing decisions, confidence updates, actor schedules and verified human feedback with native Legion Logging.
- Report evaluation and downstream task outcomes separately, including elapsed times. Distinguish deferred reviews, applied proposals and confirmed Apollo publications.
- Warn when a required client is unavailable, a signal cannot be correlated or a review expires. Preserve the active logging context and existing return values.

### Fixed
- Read Tasker trigger and action IDs, conditions on `results`, the original `function_args`, the selected engine and the registered function signature. Preserve pass-through business arguments.
- Award confidence for a keyed Tasker decision only when its destination completes. A retry cannot duplicate the signal, outcome or reward. Unkeyed callers keep the existing scoring contract.
- Record skipped, cancelled, expired and blocked tasks separately across live events and restart recovery. They leave confidence, streaks and review grades unchanged. A later confirmed result for the same destination can still count once.
- Grade reviewers once against fresh outcomes after their change. Exclude pending deliveries and clean filter rejections from failure evidence.
- Bound proactive proposals across the run. Keep diagnostic suggestions out of automatic application and leave previously applied proposals closed.
- Preserve operator decisions made while a model review is in progress. Recover interrupted attempts after `challenge.review_timeout_seconds` and ignore replies belonging to superseded attempts.
- Stop each review's evidence window when another change replaces or reverts its route. A task started during the correct window can still report its final outcome later.
- Keep GAIA delivery counts separate by synapse, target runner and function. Unassigned evaluations cannot affect a named destination's report.
- Preserve caller-supplied result and argument fields on the original two-keyword relationship evaluation interface.
- Check the digest of an accepted pass-through result on replay so a different input cannot inherit the earlier verdict.

## [0.4.41] - 2026-12-18
### Added
- Configure actor periods, task sampling, route defaults, failure reversion, baseline tracking and dampening under `extensions.synapse`. Changing the decay check period preserves hourly scoring.
- Configure proposal samples, impact weights, blast-radius thresholds and multipliers, outcome grading, reviewer history and Apollo eligibility. HIGH and CRITICAL routes still require an independent review before automatic application.
- `Legion::Extensions::Synapse::Helpers::Confidence.reported_benefit` scores distinct, attributed human assessments of verified work. Feedback from other topics has bounded influence and the latest direct rejection vetoes the approach for the current topic.
- Configure the recent scoring window, symmetric prior weight and related-topic weight under `extensions.synapse.confidence`. Keep the latest direct decision across the full validated history.
- Configure initial scores including the unknown-origin fallback, reward and penalty adjustments, streak bonuses, idle decay, ordered autonomy thresholds and the GAIA pain threshold in the same section. Standalone and persisted scoring share the validated policy and existing defaults.
- Expose the routing report, health summary and recent mutation summary as deferred, read-only tools. Private feedback scoring remains local.

### Changed
- Use keyword arguments for confidence calculations. The settings loader registers Synapse defaults for hosted and standalone calls. Invalid confidence values raise `ArgumentError` with the setting name. Require `legion-settings` 1.4.5 and `legion-logging` 1.5.0 or newer.
- Load the five existing routing models under `Legion::Data::Model::Synapse`. Read completed tasks and target function metadata through the host models. The existing schema and migrations are unchanged.
- Require `legion-transport` 1.4.32 or newer for in-process topic routing. Retain existing evaluation and pain bindings on their original exchanges.

### Fixed
- Bind the bundled Signal and Pain messages to their consumers. Keep Challenge callable when the host loads BlastRadius first.
- Respect a zero proposal limit and the configured proposal interval. Prevent a threshold change during evaluation from granting new proposal permissions.
- Restore hosted transport and remote job subscriptions. Route remote API and default Tasker and Scheduler addresses to the same runner queues while preserving the existing periodic actors.

## [0.4.40] - 2026-11-22
### Fixed
- Fingerprint shared pattern bodies so Apollo content normalization cannot collapse case-sensitive template changes into an older pattern (fixes #30).

## [0.4.39] - 2026-11-22
### Fixed
- Validate task/signal attachment before dispatch, reject missing or reassigned correlations, and preserve idempotent retries (references #18; tasker dispatcher integration remains required).

## [0.4.38] - 2026-11-22
### Fixed
- Resolve attached task identity for signal-only pain notifications and distinguish unknown or mismatched correlations from duplicate outcomes (fixes #21).

## [0.4.37] - 2026-11-22
### Fixed
- Publish stable synapse patterns through Apollo, distinguish candidates and asynchronous submissions from durable results, and retrieve versioned raw patterns before deduplicated seeding (fixes #30).

## [0.4.36] - 2026-11-22
### Fixed
- Resolve target proposal schemas from persisted function identity and the runtime tool registry, falling back to recorded keyword signatures instead of the nonexistent Discovery API (fixes #19).

## [0.4.35] - 2026-11-22
### Fixed
- Reject ambiguous legacy mutation versions and allow exact rollback by immutable mutation ID; verify monotonic history through repeated rollback branches (fixes #22).

## [0.4.34] - 2026-11-22
### Fixed
- Correlate task-only pain with its evaluation, prevent duplicate failure credit, and atomically persist outcome penalties; verify real interleaved evaluation/failure rollback (fixes #21).

## [0.4.33] - 2026-11-19
### Fixed
- Feed periodic crystallization from the latest 1000 completed parent-child task edges, retaining threshold and duplicate checks (fixes #29).

## [0.4.32] - 2026-11-19
### Fixed
- Resolve proposal and review options through native extension settings, define defaults, and emit structured runtime exceptions while propagating programming errors (fixes #32).

## [0.4.31] - 2026-11-19
### Fixed
- Claim proposal application and persist routing state, mutation history, and applied status in one transaction (fixes #23).

## [0.4.30] - 2026-11-19
### Fixed
- Report unknown downstream success rates as nil when no outcomes are complete; document reviewed recovery, retry, and decay behavior (fixes #25).

## [0.4.29] - 2026-11-19
### Fixed
- Seed zero throughput baselines from the full first traffic window and avoid unchanged baseline writes, preventing false startup spikes (fixes #24).

## [0.4.28] - 2026-11-19
### Fixed
- Wire the scheduled reviewer through transformer JSON results, prioritize fresh proposals, and persist bounded exponential review retries with expiry (fixes #27).

## [0.4.27] - 2026-11-19
### Fixed
- Start existing decay checkpoints at upgrade time and use conditional SQL multiplication without explicit locks, preserving concurrent confidence updates and newly arrived traffic (fixes #28).

## [0.4.26] - 2026-11-19
### Fixed
- Recover observe-mode confidence from confirmed downstream successes once, preserve evaluation credit provenance, and update confidence/streaks atomically in SQL; keep failure outcome handling outside a broad transaction (fixes #15, fixes #16).

## [0.4.25] - 2026-11-19
### Fixed
- Align README and agent notes with callable client/runner APIs, mutation-history simulation, automatic proposal review/application, and current tasker/Apollo integration limits (fixes #31).

## [0.4.24] - 2026-11-19
### Fixed
- Forward the injected reviewer through standalone client challenge cycles and initialize signals before application-time review checks (fixes #27).

## [0.4.23] - 2026-11-19
### Fixed
- Decay only complete idle hours since the latest activity, persisting a transactional checkpoint to prevent duplicate decay across retries and restarts (fixes #28).

## [0.4.22] - 2026-11-19
### Fixed
- Defer required challenge reviews when the reviewer is absent, fails, or abstains; retry deferred reviews and prevent unreviewed automatic application (fixes #27).

## [0.4.21] - 2026-11-19
### Fixed
- Calculate downstream success rate from completed outcomes only, expose unresolved and evaluation counts, and verify duplicate-safe task outcome correlation (fixes #25).

## [0.4.20] - 2026-11-19
### Fixed
- Keep observe-mode pass-through and clean attention rejections neutral for confidence and learning streaks; record the actual observed attention verdict (fixes #15).

## [0.4.19] - 2026-11-19
### Fixed
- Use non-overlapping autonomy ranges so mode labels match filtering, transformation, and self-modification at their inclusive lower thresholds (fixes #26).

## [0.4.18] - 2026-11-19
### Fixed
- Bootstrap zero throughput baselines from observed traffic without classifying the initial window as an anomaly; preserve batched homeostasis queries (fixes #24).

## [0.4.17] - 2026-11-19
### Fixed
- Initialize both homeostasis models on its first tick and report unavailable data explicitly (fixes #20).

## [0.4.16] - 2026-11-19
### Fixed
- Correct the documented hourly decay conversion to approximately 4.7% daily and a 14.4-day half-life (fixes #17).
- Preserve reactive repair eligibility across a failure penalty and persist consecutive successes for the existing >50 bonus, resetting the streak on failure (fixes #16).
- Connect wrapped relationship evaluation to lex-tasker 0.4.1 and subscribe to host task completion/failure events with durable task/signal correlation and duplicate outcome protection (references #18; tasker companion required).

## [0.4.15] - 2026-10-29
### Fixed
- Treat missing configured conditioner/transformer capabilities as unavailable rather than successful learning; retain legitimate observe/filter pass-through.
- Attribute reactive proposals to the signal created by that evaluation and report actual transformation execution.
- Restore standalone pain-triggered reversion, ignore pending evaluations in completed-outcome failure streaks, and return restored confidence.
- Make mutation/revert writes transactional and keep history versions unambiguous across repeated reversion, retaining actual before/after snapshots.

## [0.4.14] - 2026-06-01
### Fixed
- Homeostasis actor: convert raw signal counts to signals/minute for correct spike/drought comparison; batch all updates in a single DB transaction
- Evaluate runner: prevent double confidence adjustment when validation fails (`run_transform` already adjusts)
- Revert mutation: use unique version (`synapse.version + 1`) instead of `restored_version` to avoid version collision

## [0.4.13] - 2026-05-07
### Fixed
- `Homeostasis` actor: replace per-synapse `signals_dataset.count` with a single batched `GROUP BY` query to eliminate N+1 pool contention that caused `Sequel::PoolTimeout` on Postgres

## [0.4.12] - 2026-05-07
### Fixed
- Added challenge proposal application through the mutate runner so auto-accepted proposals can advance to `applied` and later resolve challenger outcomes.
- Averaged resolved LLM challenger confidence, auto-accepted all-abstain challenges, and ensured proactive proposals store a non-empty candidate output.
- Look up target function schemas through extension discovery when building transform proposals.

## [0.4.11] - 2026-04-22
### Fixed
- `handle_pain` now actually calls `revert` when consecutive failures reach threshold (was only setting a flag)
- `analyze_routing` stub now logs warning instead of silently returning nil
- Silent rescue blocks in `retrieve#parse_pattern` and `propose#call_llm` now log errors

## [0.4.10] - 2026-04-15
### Changed
- Set `mcp_tools?` and `mcp_tools_deferred?` to `false` — internal infrastructure extension, not an LLM-callable tool

## [0.4.9] - 2026-04-06

### Fixed
- fix Process namespace collision by using ::Process prefix for CLOCK_MONOTONIC

## [0.4.8] - 2026-03-31

### Added
- Migration 007: add blast radius columns to synapses (`blast_radius`, `propagation_depth`, `downstream_count`, `blast_radius_updated_at`)
- `Runners::BlastRadius`: BFS graph traversal computing propagation depth and downstream count per synapse; tier classification (LOW/MED/HIGH/CRITICAL) based on depth, downstream count, and throughput
- `Actor::BlastRadius`: periodic interval actor (every 30 minutes) calling `Runners::BlastRadius#compute`
- Blast radius multiplier wired into `Challenge#calculate_impact_score` (1.0x LOW, 1.5x MED, 2.0x HIGH, 3.0x CRITICAL)
- HIGH and CRITICAL synapses require LLM challenge review regardless of impact threshold
- `estimated_confidence_impact` on proposals now populated during challenge phase
- `GaiaReport#gaia_summary` includes `blast_distribution` breakdown (LOW/MED/HIGH/CRITICAL/unknown counts)

## [0.4.7] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.4.6] - 2026-03-26

### Changed
- set remote_invocable? false for local dispatch

## [0.4.5] - 2026-03-25

### Added
- Migration 006: add slow query indexes (`idx_synapses_status_throughput`, `idx_proposals_status_challenge`)

## [0.4.4] - 2026-03-22

### Changed
- Add sub-gem runtime dependencies: legion-cache, legion-crypt, legion-data, legion-json, legion-logging, legion-settings, legion-transport
- Replace hand-rolled stubs in spec_helper with real sub-gem requires (legion/logging, legion/json, legion/settings)
- Add Helpers::Lex and actor base class stubs to spec_helper for consistent test setup
- Fix Legion::JSON.dump calls in runners/promote.rb and specs to wrap kwargs in explicit hash (single positional arg)
- Force Legion::Settings.dig override in support/database.rb so lazy model definitions run against in-memory DB

## [0.4.3] - 2026-03-22

### Fixed
- Race condition in lazy model definition: concurrent threads could both pass `const_defined?` before either called `const_set`, producing "already initialized constant" warnings. Added shared mutex to all 5 `define_*_model` methods.

## [0.4.2] - 2026-03-22

### Fixed
- Add `include Helpers::Lex` to Crystallize, Challenge, Evaluate, Pain, and Propose runners so methods are callable at module level by framework actor auto-dispatch

## [0.4.1] - 2026-03-22

### Fixed
- Challenge, Propose, and Crystallize actors now include their runner modules and override `runner_class` to return `self.class`, fixing `NoMethodError` at runtime
- Decay actor converted to self-contained pattern (like Homeostasis) — no `Runners::Decay` module existed

## [0.4.0] - 2026-03-22

### Added
- Adversarial challenge phase for proposals: conflict detection, LLM challenge, weighted aggregation
- `synapse_challenges` table (migration 005) for per-challenge verdict tracking
- `Runners::Challenge` with challenge_proposal, resolve_challenge_outcomes, run_challenge_cycle
- `Helpers::Challenge` with settings, constants, impact threshold helpers
- `Actors::Challenge` polling every 60s for pending proposals
- Challenger confidence tracking with outcome-based learning loop
- Auto-accept/auto-reject thresholds for unanimous verdicts
- Client methods: challenge_proposal, challenges, challenger_stats
- New proposal statuses: auto_accepted, auto_rejected
- Impact scoring gates LLM challenge (expensive calls only for high-impact proposals)

## [0.3.2] - 2026-03-21

### Fixed
- Homeostasis actor converted to self-contained pattern — was referencing non-existent `Runners::Homeostasis` and `check_homeostasis` method, now implements `action` directly using `Helpers::Homeostasis` spike/drought checks

## [0.3.1] - 2026-03-20

### Added
- Emit `synapse.confidence_update` event on confidence adjustment for safety metrics

## [0.3.0] - 2026-03-19

### Added
- Autonomous observation mode: proposal engine for AUTONOMOUS tier (confidence 0.8+)
- `synapse_proposals` table with migration 004
- `Runners::Propose` with reactive proposals (no-template, transform failure, pain correlation)
- `Runners::Propose` with proactive analysis (success rate degradation, payload drift)
- `Actors::Propose` periodic actor for proactive analysis (every 300s)
- `Helpers::Proposals` settings helper with configurable thresholds
- Proposal hook in `Runners::Evaluate` for autonomous synapses (gated by settings)
- Client `proposals(synapse_id:, status:)` query method
- Client `review_proposal(proposal_id:, status:)` for approving/rejecting proposals
- LLM-backed proposal generation via lex-transformer LLM engine
- Proposal deduplication within configurable window
- Integration specs for full proposal workflow
- Settings: `lex-synapse.proposals.*` for master switch, reactive/proactive toggles, max_per_run, LLM engine options, thresholds

### Changed
- `lex-transformer` dependency bumped to >= 0.3.0 (requires LLM engine with engine_options)

## [0.2.3] - 2026-03-19

### Fixed
- Guard synapse model definition against missing table at require time; replace eager `class Synapse < Sequel::Model(:synapses)` with lazy `define_synapse_model` module method that checks `Legion::Data` connected and `table_exists?` before defining the constant — prevents `PG::UndefinedTable` error when gem loads before migrations run
- Apply same lazy-define guard to `SynapseMutation` and `SynapseSignal` models
- Add explicit `set_primary_key :id` and `key:` options on associations in anonymous Sequel model classes to prevent Sequel inferring `_id` column name for unnamed classes
- Call `define_synapse_model` (and related) at the top of each runner method and `RelationshipWrapper` class method before first model reference

## [0.2.2] - 2026-03-18

### Fixed
- Remove local path references from Gemfile (lex-conditioner, lex-transformer)

## [0.2.1] - 2026-03-18

### Changed
- Extract VALID_STATUSES, EVALUABLE_STATUSES, VALID_ORIGINS, VALID_OUTCOMES constants into Confidence module
- Replace inline status array in Evaluate#evaluate with EVALUABLE_STATUSES constant reference

## [0.2.0] - 2026-03-17

### Added
- `Runners::GaiaReport` with `gaia_summary` (tick-consumable stats) and `gaia_reflection` (mutation tally + summary for post-tick)
- `Runners::Dream` with `dream_replay` (read-only mutation timeline) and `dream_simulate` (what-if without modifying state)
- `Runners::Promote` pushes high-confidence synapse patterns to Apollo (threshold: confidence >= 0.9, no reverts in 24h)
- `Runners::Retrieve` seeds new synapses from Apollo knowledge entries (threshold: entry confidence >= 0.7)
- Client includes all 4 new runner modules
- 92 new specs (303 total), 96% coverage

## [0.1.0] - 2026-03-17

### Added
- Cognitive routing layer for LegionIO task chains
- Data model: `synapses`, `synapse_mutations`, `synapse_signals` tables with Sequel migrations
- Confidence scoring: starting scores by origin (explicit=0.7, emergent=0.3, seeded=0.5), event-based adjustments, idle decay, autonomy ranges (OBSERVE/FILTER/TRANSFORM/AUTONOMOUS)
- Homeostasis: spike detection (>3x baseline for 60s), drought detection (0 throughput for 10x avg interval), exponential moving average baseline tracking
- 6 core runners: evaluate (attention+transform+route+record), pain (failure handling, auto-revert), crystallize (emergent synapse creation), mutate (versioned self-modification), revert (rollback to previous version), report (aggregated stats)
- 5 actors: evaluate (subscription), pain (subscription), crystallize (every 5min), homeostasis (every 30s), decay (every 1hr)
- Transport layer: synapse exchange, evaluate/pain queues, signal/pain messages
- Standalone `Client` class with injected conditioner/transformer clients
- `RelationshipWrapper` helper for wrapping Layer 1 relationships as synapses
- 211 specs, 94%+ coverage
