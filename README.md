# lex-synapse

Cognitive routing layer for [LegionIO](https://github.com/LegionIO/LegionIO) task chains. Wraps task relationships with observation, learning, confidence scoring, pain signals, and self-governance.

## Installation

```bash
gem install lex-synapse
```

Or add to your Gemfile:

```ruby
gem 'lex-synapse'
```

## Standalone Client

Use the synapse engine with an initialized Sequel database containing this gem's migrations and Legion's data connection setting enabled. The host supplies that setup in a running LegionIO deployment.

```ruby
require 'legion/extensions/synapse/client'

client = Legion::Extensions::Synapse::Client.new
synapse = client.create(source_function_id: 1, target_function_id: 2)
result = client.evaluate(synapse_id: synapse.id, payload: { message: 'hello' })
result[:success]     # => true
result[:mode]        # => :transform (permission tier, not proof of transformation)
result[:transformed] # => false (no transform configured)
result[:result]      # => { message: 'hello' }

report = client.report(synapse_id: synapse.id)
report[:confidence]              # => 0.72
report[:signals_24h]             # => 1
report[:completed_outcomes_24h]  # => 0
report[:success_rate]            # => nil (downstream completion is unknown)
```

For configured rules, require `legion/extensions/conditioner/client` and `legion/extensions/transformer/client`, then inject `conditioner_client:` and `transformer_client:` into `Client.new`. `Client#evaluate` uses those injected clients. A successful evaluation is separate from downstream task completion.

## Logging

Use Legion Logging to follow a routing decision through evaluation, signal attachment and the downstream outcome. Evaluation logs identify the signal and permission mode. The `record_outcome` entry reports how many previously unmatched outcomes were recorded. Compare `duration_ms` for each operation with the evaluation’s stored `latency_ms`, which covers only attention and transformation.

Debug records describe thresholds, scheduled checks, confidence choices and duplicate outcomes. Warnings identify unavailable clients, missing correlations and delayed or expired reviews. Promotion reports count confirmed and submitted patterns separately.

Filter for `action=gaia_llm_call source=lex-synapse` to see when Synapse requests the LLM engine from its transformer client. Each purple `log.unknown` entry records the operation, synapse ID and prompt or template size in bytes when the input is a string. These entries count client calls, including proposal generation and review. Retries inside the transformer do not add Synapse entries. The entries omit prompt and payload contents.

## Architecture

### Three-Layer Model

```
Layer 1 (Bones)  — Explicit relationships defined by users (lex-tasker)
Layer 2 (Nerves) — Synapses wrapping relationships with learning (lex-synapse)
Layer 3 (Mind)   — GAIA cognitive coordination + Apollo shared knowledge
```

### Confidence Scoring

Each synapse has a confidence score between 0 and 1. These thresholds govern
Synapse's own rules. Conditions and transformations declared on an enrolled
Tasker relationship apply at every confidence level.

| Range | Mode | Permitted Actions |
|-------|------|-------------------|
| 0.0 <= confidence < 0.3 | OBSERVE | Log what it would do, pass through unchanged |
| 0.3 <= confidence < 0.6 | FILTER | Can suppress signals, cannot modify |
| 0.6 <= confidence < 0.8 | TRANSFORM | Can filter + transform within defined schemas |
| 0.8 <= confidence <= 1.0 | AUTONOMOUS | Generates proposals for self-modification |

Configure the routing policy under `extensions.synapse.confidence`. The settings
loader fills missing keys at startup and reload. Explicit zero and false values
survive. An invalid score, adjustment, weight or threshold raises `ArgumentError`
when used. The message identifies the setting to correct.

For standalone scoring, require the helper directly. Since version 0.4.41, the helper uses keyword
arguments for the confidence methods. These calculations need no database or broker.

```ruby
require 'legion/extensions/synapse/helpers/confidence'

scoring = Legion::Extensions::Synapse::Helpers::Confidence
score = scoring.starting_score(origin: :explicit)
score = scoring.adjust(confidence: score, event: :success)
score = scoring.decay(confidence: score, hours: 1)
scoring.autonomy_mode(confidence: score) # => :transform
scoring.can_self_modify?(confidence: score) # => false
```

| Setting | Default | Effect |
| --- | --- | --- |
| `starting_scores` | `explicit` 0.7, `emergent` 0.3, `seeded` 0.5 | Initial confidence from 0 to 1 for each origin. Existing records retain their scores. |
| `unknown_origin_score` | 0.5 | Initial confidence from 0 to 1 for an unrecognized origin. This does not change the set of known origins or the neutral human-report estimate. |
| `adjustments` | `success` +0.02, `failure` −0.05, `validation_failure` −0.03, `consecutive_bonus` +0.05 | Rewards and bonuses range from 0 to 1. Penalties range from −1 to 0. The final score stays between 0 and 1. |
| `consecutive_bonus_threshold` | 50 | Nonnegative integer. The first bonus applies on the next consecutive success, by default the 51st. A failure resets the streak. |
| `decay_interval_seconds` | 3600 | Frequency of the scheduled decay check. Confidence still decays per complete idle hour. |
| `replay_trend_threshold` | 0.5 | Minimum confidence for an improving trend in dream replay. |
| `decay_rate` | 0.998 | Multiplier from 0 to 1 per complete idle hour. Set to 1 to preserve the current score. |
| `autonomy_thresholds` | `filter` 0.3, `transform` 0.6, `autonomous` 0.8 | Inclusive lower bounds satisfying `0 < filter < transform < autonomous <= 1`. |
| `elevated_pain_threshold` | 0.3 | GAIA reports count active synapses below this value, from 0 to 1. This diagnostic threshold grants no permissions. |

Each evaluation uses its initial mode for attention and transformation. Observe-mode
pass-through and clean attention rejections leave confidence and the streak unchanged.
The stored signal retains the conditioner verdict. A confirmed downstream success
credits an observe evaluation once. An evaluation already credited cannot earn
a second reward. The in-memory helper and atomic database updates use the same
policy. Existing proposal and review controls still apply.

### Reported benefit of private work

`Legion::Extensions::Synapse::Helpers::Confidence.reported_benefit(reports:)`
accepts up to 128 attributed human reports from the learning layer, scoped to
one relationship, task domain and approach. Each report contains a SHA-256
receipt `id`, its original `order` in history, a boolean `matched` for the current
topic and a boolean `success` reported by the human. The caller joins reports
to verified work and supersedes corrected grades before scoring.

An empty history scores 0.5. Each direct report adds one vote to a symmetric
prior, which defaults to Beta(1, 1). All other topics together supply less than one vote.
The latest direct human decision across the full validated history controls
`declined`. A shorter scoring window cannot hide a direct rejection.

Configure the scoring policy under `extensions.synapse.confidence`.

| Setting | Default | Effect |
| --- | ---: | --- |
| `report_prior_weight` | 1.0 | Positive weight on each side of the symmetric prior. The combined weight must be finite. Larger values pull estimates toward 0.5. |
| `max_report_history` | 128 | Score the newest 1 to 128 distinct valid receipts after ordering and deduplication. |
| `related_topic_weight` | 1.0 | Multiply the contribution from other topics by a number from 0 to 1. Zero excludes their votes. |

The input contract accepts at most 128 rows and validates original order
indices from 0 to 127.
For example, with a window of two, valid reports at positions 104 and 127
can both count. Oversized input is rejected before scoring.

The learning layer calls this helper locally. It has no runner, HTTP route,
subscription or tool. It publishes no events and leaves task-routing
confidence, autonomy and permissions unchanged.

### Routing and maintenance settings

All paths below are relative to `extensions.synapse`. Set only the keys you need.
This example samples up to 250 completed child tasks, creates a route after five
matching pairs, and previews eligible Apollo entries by default.

```json
{
  "extensions": {
    "synapse": {
      "enabled": true,
      "crystallize": { "enabled": true, "traffic_sample_limit": 250, "emergence_threshold": 5 },
      "challenge": { "impact_weights": { "transform_mutation": 0.65 } },
      "knowledge": { "publish": false }
    }
  }
}
```

| Setting | Default | Effect |
| --- | --- | --- |
| `enabled` | true | Allow Synapse observation and evaluation. Set false to preserve loaded records while withholding those paths. |
| `crystallize.enabled` | true | Allow scheduled recovery, explicit relationship enrollment and emergent-route discovery. Set false to return an empty crystallize result without changing graph rows. |
| `routing_strategy` | `direct` | Strategy for new, wrapped and emergent routes, and seeded patterns without a strategy. Explicit choices take precedence. |
| `crystallize.relationship_ids` | `[]` | Explicitly wrap these active workflow relationships at the next maintenance tick. No relationship is enrolled by default. |
| `crystallize.outcome_recovery_limit` | 50 | Reconcile this many missed destination outcomes per maintenance tick. Zero disables reconciliation. |
| `crystallize.traffic_sample_limit` | 1000 | Maximum completed children to inspect. Zero disables automatic sampling. |
| `crystallize.emergence_threshold` | 20 | Minimum occurrences of a function pair. A call can override it with `threshold:`. |
| `pain.consecutive_failure_threshold` | 3 | Number of consecutive completed failures that triggers automatic reversion. Zero disables streak tracking and auto-revert. |
| `pain.dampening_window_seconds` | 300 | How far back to count failed signals. Zero disables dampening. |
| `pain.minimum_baseline_signals`, `pain.dampening_multiplier` | 5, 2 | Dampen when failures exceed the larger of expected signals in the window and the minimum, multiplied by the configured factor. |
| `homeostasis.window_seconds`, `homeostasis.baseline_alpha` | 60, 0.1 | Convert the observed count to signals per minute and update the moving average. Zero window skips sampling. |
| `homeostasis.spike_multiplier`, `homeostasis.spike_duration_seconds` | 3, 60 | Count a spike when throughput exceeds the scaled baseline for at least this long. |
| `homeostasis.drought_multiplier` | 10 | Count a drought after this many expected intervals with no signals. |

The first elevated sample starts the spike clock for that route and version.
With the defaults, three above-threshold samples at 0, 30 and 60 seconds
qualify at 60 seconds. Each sample uses the current moving baseline.
The actor restarts the clock after a normal or skipped sample, a gap of two
intervals or more, a settings change or an actor restart. Set
`spike_duration_seconds` to zero to report the first elevated sample.

An empty window establishes at least one window of silence. The actor adds
elapsed time across consecutive empty windows that overlap or touch. It uses
the rate at the first empty window to calculate the expected interval while
continuing to update the stored moving average. For example, one signal per
minute and a multiplier of 10 require ten minutes of observed silence.

The host reads positive timer periods in seconds when it starts each actor.
`crystallize.interval_seconds` defaults to 300, `homeostasis.interval_seconds`
to 30, `blast_radius.interval_seconds` to 1800 and `challenge.interval_seconds`
to 60. `proposals.proactive_interval` defaults to 300. The reporting windows for
`signals_24h` and `mutations_1h` always match the units in their names.

### Review and knowledge settings

| Setting | Default | Effect |
| --- | --- | --- |
| `workflow_review.enabled` | true | Allow reviews on an explicitly installed ready-goal workflow. This creates no relationships by itself. |
| `workflow_review.issue_references` | true | Allow review-only issue comparisons where both GAIA review and GitHub evaluation are enrolled. |
| `workflow_review.issue_scan_limit` | 512 | Bound the recent delivery scan that validates issue references and their evidence. Must be a positive integer. |
| `workflow_review.history_limit`, `workflow_review.window_seconds` | 256, 604800 | Bound the delivery sample and accepted age of evidence in seconds. |
| `workflow_review.min_failures` | 2 | Require this many consecutive distinct failures on one route. Must fit in the history limit. |
| `workflow_review.max_checks`, `workflow_review.citation_limit` | 5, 4 | Cap checks and recoveries separately and bound the failing task IDs cited by each finding. |
| `proposals.minimum_sample_size` | 10 | Smallest nonempty sample eligible for analysis. |
| `proposals.enabled`, `proposals.reactive`, `proposals.proactive` | true, true, true | Enable proposal learning by default. Any explicit false preserves stored proposals while suppressing the selected proposal path. |
| `proposals.success_sample_limit`, `proposals.drift_sample_limit`, `proposals.routing_sample_limit` | 100, 50, 50 | Sample recent transform attempts or completed downstream deliveries. Zero skips that analysis. The routing limit also bounds samples and review entries in GAIA reflection. |
| `proposals.pain_correlation_threshold`, `proposals.failure_context_limit` | 3, 10 | Trigger attention review after enough failures and bound the count shared with the reviewer. A zero threshold disables this trigger. |
| `challenge.impact_weights` | `llm_transform` 0.7, `transform_mutation` 0.5, `attention_mutation` 0.6, `route_change` 0.8, `unknown` 0.5 | Weight each proposal type from 0 to 1. Partial overrides preserve the other weights. |
| `challenge.enabled` | true | Enable bounded challenge/review cycles. Set false to leave existing proposals and challenges unchanged. |
| `challenge.minimum_baseline_throughput`, `challenge.maximum_throughput_factor`, `challenge.confidence_impact_scale` | 1, 2, 0.1 | Set the denominator floor and cap for observed impact, and the scale for estimated confidence impact. |
| `challenge.outcome_observation_window`, `challenge.outcome_success_threshold` | 50, 0.7 | Grade each review once on fresh evidence following application. A zero window suspends grading. |
| `challenge.challenger_history_limit`, `challenge.reasoning_limit` | 20, 200 | Limit the number of resolved reviews used to estimate trust and the characters retained from reviewer explanations. Zero history uses the starting confidence. |
| `challenge.review_timeout_seconds` | 300 | Time before another worker can reclaim an interrupted model review. Positive seconds. |
| `blast_radius.multipliers` | `low` 1, `med` 1.5, `high` 2, `critical` 3, `unknown` 1 | Scale proposal impact. HIGH and CRITICAL still require review even with a zero multiplier. |
| `knowledge.promotion_confidence_threshold`, `knowledge.stability_hours`, `knowledge.publish` | 0.9, 24, true | Require sufficient confidence and an unchanged active route for this long. Set `knowledge.publish` to false to preview entries by default. |
| `knowledge.seed_confidence_threshold`, `knowledge.query`, `knowledge.retrieval_limit` | 0.7, `synapse routing patterns`, 100 | Apply the same threshold to the Apollo query and returned patterns. Zero limit skips remote retrieval. |

Each `blast_radius.thresholds` tier applies when any limit is exceeded.
The defaults for `depth` and `downstream` are 1 and 3 for `med`, 3 and 10
for `high`, and 5 and 25 for `critical`. The `throughput` limits for `high`
and `critical` are 100 and 500 signals per minute. The highest matching tier wins.

## Runners

### Evaluate
The runner accepts `evaluate(synapse_id:, payload: {}, conditioner_client: nil, transformer_client: nil, **)`.
The client uses the clients supplied at construction unless explicitly overridden for a call.

Main signal flow: load synapse → check autonomy → run attention (conditioner) → run transform (transformer) → record signal → adjust confidence → generate proposals if AUTONOMOUS.

### Task-chain integration

Live dispatch requires the [Tasker integration](https://github.com/LegionIO/lex-tasker/pull/10). With that companion and this extension loaded, relationships explicitly wrapped
as synapses are evaluated before child task creation. Unwrapped relationships retain
the ordinary conditioner/transformer pipeline. Suppressed or unavailable evaluations
do not dispatch a child; accepted evaluations pass their result directly to the target
without applying the relationship's rules a second time. Task payloads must be hashes.
Delayed children retain the evaluated payload and its signal correlation.

From Synapse 0.4.53, a registered relationship keeps its declared conditions
and transformation even when failures lower confidence into FILTER or OBSERVE.
For example, if the relationship maps the source result to
`{ synapse_id: 3 }`, the destination continues to receive that argument.
An unavailable required operation prevents dispatch. A changed destination or
inactive relationship cannot reuse an earlier decision.

Edit a declared rule on its relationship. A conflicting Synapse proposal stays
available for review and cannot replace that rule. Where the relationship
leaves a field open, Synapse can still apply a learned rule within its
confidence limits. Standalone evaluations keep their existing behavior.

Run Synapse migration 013 before using Tasker evaluation keys. The host runs
this extension migration while building Synapse against a connected Data store.
It leaves unkeyed history intact. Each tracked child has a key derived from
the parent task, relationship and result position. Repeated deliveries recover
the original decision, including rejections. Only changed transformed results
are copied to the decision receipt. For a pass-through, the receipt keeps a
digest of the accepted result and refuses different content under the same key.
A successful keyed decision earns confidence
once the destination completes. Standalone evaluations and untracked polls keep
their existing behavior.

The LegionIO host's `task.completed`, `task.failed`, `task.skipped` and `task.cancelled`
events update the correlated signal by task ID and target runner/function. Older
hosts may send a skip or cancellation as the status inside a `task.failed` event.
Synapse records skips, cancellations, expirations and blocks as neutral. They leave
confidence, success and failure streaks, and proposal grades unchanged. A later
confirmed result for the same destination can replace a neutral outcome once.
Intermediate events and retries provide no delivery evidence.

A stopped or disabled Synapse leaves ordinary relationships unwrapped and
does not score later task events. A child that already has a Synapse signal
must wait for that integration. During a database switch, an active Synapse
rejects work until its route and signal models use the current connection.

If another worker completed the task or the process missed that event, Crystallize
also checks persisted terminal tasks. The relationship, function ID, runner name
and function name must all match the attached signal. Late events use the same
conditional write and cannot repeat a confidence adjustment.

### Pain
`handle_pain(synapse_id:, task_id: nil, signal_id: nil, **)`

Downstream failure handler. Task notifications must identify a correlated evaluation through `signal_id` or a unique `task_id`. Redelivery is neutral. Uncorrelated task notifications return an error. Calls without either ID record a manual failure. Pending evaluations do not interrupt the completed-outcome failure streak. The outcome and confidence penalty commit together. Three consecutive completed failures trigger reversion by default.

### Revert
`revert(synapse_id:, to_version: nil, mutation_id: nil, trigger: 'pain', **)`

Restores a mutation’s `before_state`. `to_version` identifies the mutation being undone, rather than a target live-state version; omit it to undo the current live version. New history sequence numbers always exceed every prior history version, even after rollback lowers the live version. Legacy duplicate versions return an ambiguity error without changing state; use the immutable `mutation_id` to select exactly one historical row. Specify only one selector. Reversion appends a history entry and preserves existing identifiers.

### Crystallize
`crystallize(signal_pairs: nil, threshold: 20, **)`

Creates emergent synapses for source and target pairs meeting the threshold.
Omit `signal_pairs:` to sample completed tasks when the host task model is loaded.
An explicit empty array skips discovery.

### Mutate
`mutate(synapse_id:, mutation_type:, changes:, trigger:, **)`

Versioned self-modification. Records before/after state snapshots.

### Report
`report(synapse_id:, **)`

Aggregates stats: confidence, status, 24h signal count, success rate, last mutation.

### Dream
`dream_replay(synapse_id: nil, **)` returns mutation-history metadata and a timeline. `dream_simulate(synapse_id:, mutation_type:, changes:, **)` changes a copy of the routing state and estimates confidence by assuming one success. Neither executes historical payloads or empirically validates a proposed change; routing state is unchanged.

### Propose / Challenge
`propose_reactive(synapse:, payload:, signal_id:, attention_result:, transform_result:, transformer_client: nil, **)` generates proposals from evaluation evidence. `propose_proactive` analyzes stored signals. The client exposes `proposals(synapse_id:, status: nil)` and `review_proposal(proposal_id:, status:)` for review.

`challenge_proposal(proposal_id:, transformer_client: @transformer_client, **)` and `run_challenge_cycle(transformer_client: @transformer_client, **)` use the client's injected reviewer by default; runner defaults are nil. The cycle challenges pending/deferred proposals and automatically applies auto-accepted proposals. See required-review rules below. `apply_proposal(proposal_id:, **)` handles explicit approvals or auto-acceptance; `resolve_challenge_outcomes(proposal_id:)` scores observed challenger outcomes. Query methods are `pending_challenges`, `challenges(proposal_id:)`, and `challenger_stats`.

### GAIA, knowledge entries, and blast radius

`gaia_summary(**)` returns aggregate health. `gaia_reflection(**)` adds recent mutation information,
`workflow_outcomes_1h` and `pending_reviews`. These reflect the shared workflow catalog.
Each synapse, target runner and function has its own counts. Signals without a destination
stay in their own group. The report counts confirmed successes and failures, pending work, evaluations
without an attached task, filter rejections and transform failures. The review entries
identify the synapse, proposal, trigger and review state. A human's preferences come
from their separate, scoped feedback.

`promote(synapse_id: nil, apollo_client: nil, publish: true, **)` publishes through the optional loaded `Legion::Apollo` client or an injected client implementing its `ingest`/`retrieve` API. Under the default settings, eligible synapses are active, have confidence at least 0.9, are at least 24 hours old, and have no mutations in the last 24 hours. `publish: false` previews `candidates`. Candidates never count as published. `promoted` and `count` require a persisted entry ID or Apollo's persisted-duplicate result. Async responses appear only in `submitted`. They do not establish durable storage. Failures appear in `errors`, and unavailable Apollo returns an explicit error. Apollo deduplicates identical content by hash and treats a changed snapshot as a new pattern.

`retrieve_and_seed(knowledge_entries: nil, apollo_client: nil, query: 'synapse routing patterns', limit: 100, **)` retrieves through Apollo before seeding. Supplying `knowledge_entries:` retains offline import support. Pending/failed queries create no synapses. Candidates require Apollo confidence of at least 0.7 by default. New patterns carry the versioned `legion.synapse_pattern` marker inside preserved raw content, so Apollo's generic procedure/fact classification and summaries do not discard pattern identity. Unknown versions and invalid endpoint IDs are rejected. Existing source/target pairs are skipped. Shared patterns require the same shared function catalog.

Standalone clients can receive `apollo_client:` at construction. Synapse always requests global scope; Apollo installation, startup, authorization, and durable backend availability remain operator responsibilities.

`compute(**)` recomputes blast-radius tiers from the active routing graph. The `blast_tier(synapse_id:, **)` job returns `{ success: true, synapse_id:, tier: }`, or `{ success: false, synapse_id:, error: }` for an unknown synapse. Standalone `Client#blast_tier` retains its tier-or-nil query result. The multiplier and model-review predicates are implementation helpers, excluded from job discovery; existing standalone Client callers retain them.

The `pending_challenges(limit: nil, **)` job returns `{ success: true, proposals: [...], count: }` with plain proposal hashes. Its optional limit must be a positive integer. Standalone `Client#pending_challenges` retains model records. `run_challenge_cycle` includes `success: true` alongside its challenged, deferred, applied and resolved counts, including disabled and empty cycles. These result shapes describe the operation; they do not establish broker delivery or a real task outcome.

## Relationship Wrapper

Use the ID returned by a workflow installation to enroll exactly the intended
relationship. On a host with the shared Data models loaded, the manual form is

```ruby
client = Legion::Extensions::Synapse::Client.new
status = client.relationship_status(relationship_id: 42)
client.enroll_relationship(relationship_id: 42) if status[:success] && !status[:enrolled]
```

Inspection reads the active relationship and registered endpoints. Enrollment
requires an active, remotely callable destination. The source can be local.
Inspect a disabled relationship with `include_disabled: true`. Neither operation
reactivates a disabled relationship or replaces a conflicting route.

For automatic enrollment, set `extensions.synapse.crystallize.relationship_ids`
to a list of positive relationship IDs such as `[42]`. The Crystallize timer
skips unavailable targets and existing enrollments. Repeated ticks preserve the
route ID, confidence and mutation history. Removing an ID from the configuration
stops future enrollment and leaves existing records alone. Passing explicit
`signal_pairs:` to `crystallize` runs only that sample.

The wrapper reads `trigger_id`, `action_id` and `engine` from a Data relationship.
A condition can reference `results.label` and `function_args.scheduled`. The
JSONPath engine can select `$.results.record` for the destination. Callers pass
the relationship through the named `relationship:` keyword.

```ruby
relationship = { id: 42, trigger_function_id: 1, function_id: 2,
                 conditions: '{"all":[{"fact":"results.label","operator":"equal","value":"warehouse"}]}',
                 transformation: '{"template":"$.results.record","engine":"jsonpath"}' }
synapse = Legion::Extensions::Synapse::Helpers::RelationshipWrapper.wrap(relationship: relationship)
```

### Review a workflow after GAIA prepares a goal

Enroll the workflow relationships you want to measure first. On a host with the
GAIA workflow command, register Executive, Tasker and Synapse against the same
catalog. Upgrade every consumer to Tasker 0.4.2 and Synapse 0.4.43 or later.
The host and Executive must persist a successful `ready` receipt on the completed
goal task. Inspect and preview the dedicated review relationship before enabling it.

```sh
legionio workflow gaia-review status
legionio workflow gaia-review enable --dry-run
legionio workflow gaia-review enable
legionio workflow gaia-review history --json
```

Tick already runs the local Executive goal. When it reaches `ready`, Tasker
delivers the status through `gaia.workflow.review` to
`Legion::Extensions::Synapse::Runners::GaiaReport#review_workflow`. This job
has no MCP tool. Synapse verifies the parent receipt, child IDs, active
relationship, target and evaluation key before measuring other enrolled routes.
It uses the exact task tenant. An omitted tenant selects only unscoped tasks.

After the Host extracts its legacy command, callers using
`require 'legion/workflow/gaia_review'` receive the same Synapse-owned workflow
policy. The compatibility entry leaves an already loaded Host definition intact.

An owner enable records the full native Loader install receipt alongside the
observation binding. JSON status and history preserve that exact receipt for a
future supported rollback; older routes without an owner-captured receipt report
it as unavailable rather than reconstructing graph history.

After a native generic withdrawal has restored the exact legacy relationship and
the selected chain is inactive and empty, use the owner restore command to clear
only the stale observer binding. It requires the exact Loader receipt file and
the restored native revision; its dry run performs the same validation without
writing. It never creates, activates or changes a relationship or chain.

```sh
legionio workflow gaia-review restore --dry-run --expected-revision=RESTORED_REVISION --install-receipt-file=receipt.json
legionio workflow gaia-review restore --expected-revision=RESTORED_REVISION --install-receipt-file=receipt.json
```

```ruby
report = client.workflow_reviews(since: Time.now - 3600, limit: 5)
report[:checks]     # recurring failures with the route and failing task IDs
report[:recoveries] # first successful task after a qualifying failure streak

history = client.workflow_reviews(include_reviews: true, limit: 5)
history[:reviews]   # newest verified task IDs, measurement flags and counts
```

The reader verifies the latest completed report against its source deliveries.
A fresh success invalidates an earlier failure check immediately. The next
completed review can report the recovery. A review with no qualifying delivery
evidence reports `measured: false`. These findings describe technical outcomes
and contribute no personal preference scores.

A completed review earns delivery credit only when its saved report agrees
with the original ready receipt and the deliveries visible at review time.
A valid idle report can earn that credit with no independent findings.
Missing or inconsistent reports leave the signal `unverified`. The next
bounded recovery pass can still process other work. A matching failure can
settle this held review once. Already scored outcomes remain final.

When showing a prediction, the reader checks the original review, tenant,
route version and evidence. If the issuing review has been withdrawn or no
longer matches, an independently observed recovery can remain visible without
the earlier proposal, vote or grade. Stored history is unchanged.

With `include_reviews: true`, verified jobs appear in `reviews` with
`task_id`, `measured`, `check_count` and `recovery_count`. The reader inspects
at most the smaller of `limit` and `workflow_review.max_checks` completed jobs.
An idle job has a task ID and zero counts. No verified run leaves `reviews`
empty. The optional `challenge_verdict` on a finding records the reviewer's
vote separately from its later outcome. The host's `--history` command shows
these counts and verdicts for its configured tenant. Omit `--json` for a table.

The normal Challenge timer records one `workflow_review` prediction per
uninterrupted failure streak. It uses the next independent completed delivery
on the same route version to grade that prediction. A success disproves it.
A failure confirms it. A skipped, cancelled or repeated task has no effect.
New forecasts require both the parent and child to arrive after the prediction.
Each scan stops at the newest eligible signal ID present when it begins.
Deliveries arriving during the scan remain available to the next pass.

Late children of earlier parents can end one streak and begin another before
either question has an independent answer. In 0.4.54 and later, a delivery
that qualifies for both questions grades only the newer one. The older
question expires without a grade. A separate answer from a parent known to
the later question can still grade the earlier one. A missing or inconsistent
boundary defers grading until Synapse can verify the evidence.

On Synapse 0.4.52 or later, findings in `checks` and `recoveries` can include
these fields alongside the proposal and challenge IDs.

| Field | Meaning |
| --- | --- |
| `predicted_outcome` | The recorded forecast. The failure streak rule predicts `failed`. |
| `observed_outcome` | The verified `failed` or `success` result of the delivery that graded this forecast. |
| `challenge_outcome` | Whether the forecast was `correct` or `incorrect`. |
| `recovery_id` | The first successful task after the streak. This can be later than the graded task. |

For example, a correctly predicted failure followed by recovery still reports
`predicted_outcome: 'failed'`, `observed_outcome: 'failed'` and
`challenge_outcome: 'correct'`. A pending challenge has no observation or grade.
An older vote must identify the exact independently verified task. A historical
grade can remain when evidence for the observation is missing or withdrawn.
Treat an absent observation as unknown. Reading these fields never awards credit.
Ordinary task completion describes delivery. Candidate quality and human benefit
each require their own evidence.

These proposals stay `review_only`, even after operator approval. The usual
proactive and challenge settings bound creation and grading. All numeric
`workflow_review` settings require positive integers.

Use `legionio workflow gaia-review --disable` to stop new reviews and retain
the relationship and its history. Already loaded clients also suspend review
admission, reads and grading when either `extensions.synapse.enabled` or
`extensions.synapse.workflow_review.enabled` is false.

The host records `after_task_id` on the dedicated relationship when it starts
or re-enables the workflow. Only newer Executive parents can start a review.
A delayed check or queued job from the previous interval cannot start one.
Completed reviews and grades remain available after re-enabling. Status and
preview leave the cutoff alone. Older relationships without options keep their
original behavior until re-enabled. Other workflows keep their own options.

### Evaluate real GitHub changes

The optional `github.technical.eval` workflow supplies technical observations.
For origin-aware review use a host with the `github-eval` workflow command,
GitHub 0.3.12, Eval 0.3.20, Scheduler 0.4.2, Tasker 0.4.3 and Synapse 0.4.48 or later. Enable
`extensions.github.technical_events.enabled` and `extensions.eval.canary.enabled`,
configure `extensions.github.technical_events.repositories` and start the
upgraded workers before enabling the workflow.

```sh
legionio workflow github-eval --dry-run
legionio workflow github-eval --enable
legionio workflow github-eval --history --json
```

Scheduler invokes GitHub's `TechnicalEvents#collect` for each configured
repository. Tasker forwards one recorded change to Eval's
`Canary::Runners::Technical#evaluate_change`. Synapse uses the existing
unique signal key to associate that change with its original Tasker parent.
Repeating the same parent reuses its decision. A later poll of the same
revision cannot trigger another evaluation for the same tenant.

The `technical_canary` relationship has a fixed source, destination and
argument shape. Synapse cannot replace its filter, transform or route.
An open issue is a neutral observation. A merged pull request contributes to
confidence only when stored checks agree with the completed evaluation and
both receipts carry a screened origin. A worker exception, a conflicting
result or unverified origin cannot reward or penalize a route.

Each GitHub episode in `workflow_reviews` reports `origin_status`. Only
`screened` qualifies for independent use. All failures in the episode and
its recovery, if present, must qualify. The result remains visible as
`unverified` if even one delivery lacks evidence. Ordinary workflows keep
their existing result shape.

When a GAIA review runs, it groups these deliveries by tenant, route version
and repository. A later passing change in that repository ends the streak.
That result makes no claim about whether an earlier defect was repaired.
Use `legionio workflow github-eval --disable` to stop this workflow.

### Check a proposed issue reference

With both review and GitHub evaluation enrolled, the existing Challenge timer
can test whether a change is suitable as a reference for a future comparison.
The collector and evaluator supply closing event metadata and origin. With
older companions, saved facts can remain visible without qualifying as
independent evidence.
Set `extensions.synapse.workflow_review.issue_references` to `false` to
suspend these questions and reads. The normal observation window, proactive
proposal limit and challenge budget apply. When the budget fills, repositories
that have waited longest get priority. Within a repository the next cycle
takes the oldest waiting issue, using its latest revision and skipping
issues with an already observed matching merge. The reader checks up to
`workflow_review.issue_scan_limit` recent deliveries and presents newer source
events first. Once support leaves that window it cannot authorize a reference.

On PostgreSQL with `SKIP LOCKED` support, a signal's foreign-key check can
proceed while a reviewer reserves the route. If another writer owns the
route, the timer leaves the remaining questions and grades for its next
scheduled cycle. It checks the current route and source records again
before writing a proposal or grade.

Use `legionio workflow github-eval --history --json` on a host with reference
history support. From a connected host, the public client reads the same
configured tenant and returns no issue or pull-request text.

```ruby
client = Legion::Extensions::Synapse::Client.new
history = client.issue_reviews(tenant_id: Legion::Settings.dig(:data, :tenant_id), limit: 5)
history[:reviews].map do |row|
  row.slice(:repository, :issue_number, :change_number, :source_task_id, :task_id,
            :source_signal_id, :signal_id, :proposal_id, :challenge_id, :status,
            :prediction, :challenge_outcome, :eligible_reference, :backfill,
            :origin_status, :source_origin_status, :target_origin_status)
end
```

Each `observed_issue` asks whether a subsequent merge explicitly linked to
the recorded issue revision will close it and pass its required checks.
When no issue question applies, `next_measurement` uses the last complete
change's reference eligibility as its prediction for the next unseen
independent measurement. The timer records the question before admitting
a grade. A task that already existed then cannot answer the question.
Each comparison stays on one tenant, repository and version of the route.

Starting in 0.4.55, Synapse reserves a merge for an issue only after
recording a question about that issue. If a merge links several issues,
the most recent issue revision with a question takes priority. An issue
observed between challenge cycles cannot divert a merge on its own.
A reservation survives temporary loss of origin evidence, but grading
waits for that evidence to return. Each merge can answer only one
question. Replaying history preserves the delivery that earned each grade.

The first screened measurement can settle an open question. Intervening
unverified deliveries never grade it. For a historical comparison,
`status: 'verified_closure'` describes what happened, while
`eligible_reference` additionally requires both current origin checks.
A recorded vote remains historical if either side loses eligibility.
If another forecast starts while the earlier source is unavailable, the
earlier one can still use that next source as its answer. It cannot claim
the later forecast's subsequent delivery when its local receipt returns.

If both stored receipts for a delivery predate origin fields, the optional
GitHub reader can confirm a local recheck for that exact parent. Use
`Legion::Extensions::Github::Client.new.recheck_technical_origin(parent_id: parent_id)`
on the host that owns the local cache. Recheck each relevant parent separately.
Reading Synapse never contacts GitHub, rewrites tasks or retroactively changes
route confidence. A missing or expired local receipt withdraws eligibility.

Some older JSON adapters included whitespace when encoding the tenant and
repository. New signals always use compact JSON. The reader recognizes the
exact earlier encoding with the same event identifier. A historical match
preserves the original closure and vote as unverified. A retry or later poll
cannot create a second signal under the current encoding. A conflicting
result digest also blocks replay. No task, stored key or grade is rewritten.

| Observation | What can be concluded |
| --- | --- |
| `open`, `pending` | An issue remains open or an independent measurement is pending. |
| `unconfirmed` | A claim, truncated list or mismatched closing event cannot establish a usable reference. |
| `no_reference` | A complete measured change has no matching GitHub closing reference. |
| `rejected_checks` | The linked change has failed required checks. |
| `reopened` | A later reopening withdraws eligibility. |
| `verified_closure` | The closing event identifies the exact merge and the recorded required checks on its head passed. |

Only an independently graded `verified_closure` can return
`eligible_reference: true`. The grade measures the prediction. An incorrect
prediction can still reveal a useful reference. A `backfill: true` grade
compares historical inputs in the order this installation received them.
It cannot establish a prediction made before the actual merge.
These questions cannot modify routes, authorize a deployment or establish
human satisfaction. A reference is evidence for a separate evaluation.

## Data Model

Synapse owns its migrations and the five models under `Legion::Extensions::Synapse::Data::Model`.
The host loads them after migration. Standalone clients load each model on first use
against the initialized Sequel connection.

Version 0.4.58 restores the framework's extension-local model names. Direct Ruby
references must use `Legion::Extensions::Synapse::Data::Model::Synapse` and its sibling
model classes in place of `Legion::Data::Model::Synapse::*`. The former constants have
no aliases. Client and runner operations, database tables, IDs and migrations retain
their existing contracts.

| Model | Table | Records |
| --- | --- | --- |
| `Synapse` | `synapses` | Routing rules, confidence, status and blast radius |
| `SynapseMutation` | `synapse_mutations` | Versioned history |
| `SynapseSignal` | `synapse_signals` | Evaluation and delivery outcomes |
| `SynapseProposal` | `synapse_proposals` | Proposed changes and review status |
| `SynapseChallenge` | `synapse_challenges` | Review verdicts |

An ordinary relationship can retain an `observation_binding` on its existing
Synapse row: `chain_id`, `after_task_id`, the original Loader install
`definition_digest`, and its distinct stored `revision`. Synapse compares the
stored revision with `Loader.status`; it never reconstructs the definition digest
or substitutes Tasker's operational graph revision. Nil keeps legacy semantics.
Three-field records without the stored revision remain unverified.

The existing outcome listener and bounded recovery automatically observe genuine
bound work, checking native task/parent identity, scope, attempts, final arguments
and the original child key. They neither issue execution claims nor dispatch work.
An existing bound signal is scored only when the persisted child's status matches
the outcome. Premature or contradictory event hints leave it pending for recovery.
Existing signals and attachments take precedence. Ambiguous older fanout and
legacy overlap remain unassessed instead of earning unsupported confidence credit.

`Helpers::RelationshipWrapper.conversion(relationship_id:, chain_id:,
expected_revision:)` returns the original ID, before/after definition, provenance,
cutoff and native preview without writes. Unsupported nil-chain adoption returns
the actual Loader conflict and never creates a replacement ID. Loading, status
and preview never populate a missing binding; normal owner operations retain
bindings only from actual native install receipts.

## Transport

Hosted Synapse declares both data and transport requirements. The host owns
the periodic actors, evaluation and pain subscriptions, and generated
subscriptions for the remaining job runners. The standalone scoring helper
and client do not start a scheduler or require a running broker.

| Producer | Exchange | Example routing key | Queue |
| --- | --- | --- | --- |
| Remote API or generated runner message | `lex.synapse` | `lex.synapse.runners.report.report` | `synapse.report` |
| Tasker or Scheduler with default catalog entries | `synapse` | `synapse.report.report` | `synapse.report` |
| Signal message | `task` | `synapse.signal` | `synapse.evaluate` |
| Pain message | `task` | `synapse.pain` | `synapse.pain` |
| Direct evaluation trigger | `task` | `synapse.evaluate` | `synapse.evaluate` |
| Task failure trigger | `task` | `task.failed` | `synapse.pain` |

Each job targets one queue. Use one address per publication. Earlier hosts
can still deliver evaluation and pain keys on `task`, or `task.failed` on
`lex.synapse.task`. These aliases use the same consumers. In-process topic
routing requires `legion-transport` 1.4.32 or later.

Fleet or Tasker jobs need the extension, runner and function registered in the host catalog.
A remote job carries the function and its keyword arguments, for example
`{ function: 'report', args: { synapse_id: 42 } }`. The existing maintenance
timers retain their own triggers. Operators can still choose local dispatch
through the host's runner settings.

### LLM tools

Tool discovery is opt-in. The reporting runners expose three deferred,
read-only operations through the host registry.

| Tool | Purpose |
| --- | --- |
| `legion-synapse-report-report` | Inspect a synapse's confidence and delivery counts by `synapse_id`. |
| `legion-synapse-gaia_report-gaia_summary` | Summarize routing health and blast radius. |
| `legion-synapse-gaia_report-gaia_reflection` | Inspect shared workflow outcomes, review requests and recent mutation counts. |

These reports exclude rule bodies and individual human assessments. Routing
changes, proposal execution and knowledge publication remain separate from
LLM tool discovery.

## Dependencies

- `legion-data` >= 1.7.3 with migration 071 for the relationship's transformation engine and native task idempotency keys
- `legion-settings` >= 1.4.5
- `legion-logging` >= 1.5.0
- `legion-transport` >= 1.4.32
- `lex-conditioner` >= 0.3.0
- `lex-transformer` >= 0.3.0
- Ruby >= 3.4
- [LegionIO](https://github.com/LegionIO/LegionIO) framework (for AMQP actor mode)
- Standalone Client works without the framework (requires Sequel + database)

### Outcome reporting

`report(synapse_id:)` measures the last 24 hours by signal creation time. `success_rate` is successful downstream outcomes divided by completed outcomes (`success` plus `failed`), and is `nil` when none are complete. `completed_outcomes_24h`, `successful_outcomes_24h`, and `failed_outcomes_24h` expose that denominator. `neutral_outcomes_24h` counts terminal skips, cancellations, expirations and blocks separately. `unresolved_signals_24h` includes pending tasks and evaluations without a dispatch record. `evaluation_successes_24h` counts successful evaluation or pass-through records regardless of downstream completion.

`Integration.attach_task` associates an evaluation signal with its downstream task and target runner/function. `Integration.record_outcome` and the installed host task event listeners finalize that same signal once; duplicate or conflicting completion notifications do not create another attempt. Live task-chain attachment requires the dispatcher caller in [lex-tasker PR #10](https://github.com/LegionIO/lex-tasker/pull/10), tracked in [#18](https://github.com/LegionIO/lex-synapse/issues/18). Attachment is idempotent for the same task and target; missing signals and attempts to reassign a signal raise before publication so the dispatcher can retry safely. Synapse alone cannot intercept tasker publication.

### Required proposal review

Synapse records each review attempt and its recovery time before calling the
provider. Other workers can retry a stalled attempt after the timeout, subject
to the configured attempt limit. A late reply cannot replace a newer verdict
or an operator decision. No database transaction spans the model call.

The challenge cycle automatically applies auto-accepted proposals. HIGH/CRITICAL blast radius or impact at/above the configured threshold requires a completed LLM review before automatic acceptance/application. Missing reviewers, errors, malformed responses, and abstentions leave the proposal pending with `challenge_state: deferred`; the cycle reports a `deferred` count. The scheduled actor constructs a transformer client and requests a JSON verdict; standalone clients use their injected reviewer. New proposals have priority over due retries. Incomplete or unavailable reviews use persisted exponential backoff (300 seconds initially, capped at 3600) and expire after three attempts. Configure `review_retry_seconds`, `review_max_retry_seconds`, and `review_max_attempts` under `extensions.synapse.challenge`. Explicit operator approval can still reopen an expired proposal. Lower-impact proposals retain conflict-based automatic decisions. Explicit operator approval remains a separate application path.

### Idle decay timing

On PostgreSQL, use one session time zone for all workers sharing the same Synapse tables. The route and signal timestamps store wall time without an offset. Starting in 0.4.51, the evaluator stores each new observation in the session zone; 0.4.56 applies the same session-instant boundary to mutation and review cutoffs. Decay reads those values as instants and stops at the earlier of the database and application clocks. The active-route query includes the latest signal for each route.

Upgrade every writer and reader together. A checkpoint already ahead of the database clock stays unchanged. Look for `reason=future_checkpoint` in the decay log and compare `ahead_seconds` with the worker clocks and PostgreSQL session zones. Decay resumes after a full idle hour beyond that checkpoint or a newer signal, whichever came later. Earlier confidence adjustments and history stay intact. This release does not require a migration.

During the repeated fall hour, a checkpoint can lose its UTC offset when stored. The actor waits for a checkpoint it can read back as the same instant and catches up once if the route remains idle. PostgreSQL interprets an ambiguous existing signal as the later occurrence, which can defer decay by one hour.

For the optional PostgreSQL integration specs, use a disposable local cluster with a private Unix socket directory, a `fixture` role and a `postgres` database. Set `SYNAPSE_TEST_PG_SOCKET` to that directory and `SYNAPSE_TEST_PG_PORT` if the port differs from 5432. The full suite uses temporary tables in rolled-back transactions. Its SQL-generation checks run without a PostgreSQL server.

Only active synapses with at least one complete hour since their most recent signal are eligible for idle decay. The actor applies `decay_rate ** elapsed_whole_hours` (default rate 0.998), measuring from the latest of creation time, last signal, and the persisted `last_decay_at` checkpoint. A recent signal resets the idle interval. Fractional hours remain for the next tick. A delayed tick or restart catches up the current idle interval; repeated ticks do not apply the same hours twice. Confidence is multiplied in SQL and the checkpoint advances in the same conditional update, without an explicit row lock. Changed checkpoints and newly arrived signals prevent stale ticks from writing. Existing rows receive the upgrade timestamp as their initial checkpoint so pre-upgrade idle hours are not charged twice.

### Proposal and review settings

Configure `extensions.synapse.proposals` and `extensions.synapse.challenge` using symbol keys through `Legion::Settings` (JSON configuration keys are normalized by the loader). Defaults are exposed by `Legion::Extensions::Synapse.default_settings`. Standalone clients use the same settings and defaults. Migrate the former top-level `lex-synapse` section to `extensions.synapse`; that legacy path is no longer read.

`extensions.synapse.proposals.max_per_run` bounds the number of new proactive
proposals across all routes in a single run. Set it to zero to disable proactive
proposals while keeping reactive evaluation enabled. Set
`extensions.synapse.challenge.max_per_cycle` to zero to suspend challenge cycles.

The proactive analysis checks actual completed destination outcomes separately
from transform attempts. Clean filter rejections do not count as failed
transforms. Diagnostic suggestions have `challenge_state: review_only` and
remain visible for investigation. They cannot be installed as templates or
routing strategies. A review of an applied change waits for the first complete
window of new evidence. A later mutation or reversion closes that window.
An earlier task can finish after the route changes and still count for the
version that evaluated it. A linked delivery requires a final task outcome.
Standalone routes can still use measured transformation results.

By default, scheduled crystallization samples the latest 1000 completed child tasks through `Legion::Data::Model::Task` and groups their parent/child function IDs. At least 20 sampled edges are required for an observing emergent synapse. Failed or pending children do not count. Existing function pairs are skipped on later cycles. Standalone callers can supply `signal_pairs:` explicitly. An empty array disables collection for that call.

Transform proposals resolve numeric target function IDs through the shared function/runner/extension catalog to registered tool input schemas. If no rich schema is registered, recorded keyword signatures supply property names and required arguments without inventing types. Standalone databases without the host catalog use an empty target schema.

## License

MIT

The review owner preserves Executive's complete committed ready receipt (`success: true`, `status: 'ready'`, and `initiative: { status: 'ready', stage: 'verify' }`) and requires the bound child's arguments to match that parent result exactly. The historical two-field ready receipt remains supported. Extra or contradictory fields do not establish readiness.

For a future owner-selected review install, `Workflow::GaiaReview#call(scope_kind: ..., **)` and `workflow gaia-review enable --scope-kind ...` accept the scope kind explicitly declared by that owner. No scope kind is inferred from a chain name or ID. Existing relationship options are retained and conflicting scope refuses. Status/history expose the stored `scope_kind` and original `install_receipt`; missing historical scope remains nil. Loader's stored revision and Tasker's operational graph revision remain distinct commitments.
