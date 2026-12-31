# Changelog

All notable changes to this package are documented in this file.
The format follows Keep a Changelog, and versions follow semantic versioning.

## [Unreleased]

### Fixed

- Audit hardening (workflow log TOCTOU / unbounded growth / forged
  identity / crafted-WAL trap): log reads are capped
  (`MAX_LOG_BYTES`) and no-follow with regular-file and inode
  verification, and appends/truncates open no-follow and
  fstat-verify kind, exact acknowledged length, link count and
  0600-class permissions before writing at the acknowledged
  offset — a log path swapped for a symlink, FIFO or device is
  refused instead of being read through, appended to or truncated.
  Replay no longer rescans the rest of the log per record.
  `MAX_ACTIVE_EXECUTIONS`, `MAX_ATTEMPTS` and
  `MAX_RETAINED_SIGNALS` bound active executions, retry budgets
  and signal tombstones live and on replay; anonymous signal
  payloads drop on consumption. Start/snapshot uids are recomputed
  from id/key/definition/input (legacy `legacy-<id>` still
  replays). `unescape` compares code bytes directly instead of
  slicing across a multi-byte boundary, so a crafted `%x<emoji>`
  field no longer traps replay. CI actions are SHA-pinned on
  ubuntu-24.04 and CI runs ci-smoke.

### Fixed

- Audit fixes: `advance` no longer mutates the clamped clock before
  appending — the clock now moves only inside append's apply, under
  the rollback journal (the trailing `N` clock record carries the
  observed time), so a failed append leaves `last_now_ms` exactly
  where it was instead of poisoned into the future. Keyed-start
  dedupe normalizes `max_attempts`/`comp_max_attempts` of 0 to 1
  before comparing, minting the uid, and persisting, so a
  struct-literal definition with 0 budgets deduplicates against
  itself and against the normalized `activity_step(..., 1)`
  spelling instead of conflicting on every retry.

- Perf r5: the append/note path no longer clones or scans all
  executions and retained history per append. In-memory indexes
  (execution id/key/uid), per-execution history buckets with an
  amortized head compaction, tombstone slots, a settle-order heap
  for terminal-retention pruning and an undo journal for append
  rollback make find/save/note/start-dedupe/prune/rollback O(1)
  amortized (heap pop O(log n)) in executions and retained events.
  Indexes are rebuilt by replay and never persisted: the WAL format
  and bytes for a given workload are unchanged. The single-writer
  fence still compares the whole on-disk log per durable append
  (O(log size), bounded by compaction) — that is what catches a
  same-length in-place edit of an earlier record.

### Fixed

- Differential-review r4: terminal executions are no longer retained
  without bound — at most `MAX_TERMINAL_RETAINED` (1024)
  non-resumable settled executions (most recently settled, with
  history and keyed dedupe) are kept in memory, on replay and in
  compaction snapshots, while active and resumable-compensation
  executions are never pruned; a pruned key may start a fresh
  execution with a new id/uid, and a forged record for a pruned
  execution is rejected instead of resurrecting it. Event budgets
  no longer overshoot: a budget of 1 records no attempt+outcome pair
  (handler not called, truncation/deferral reported) instead of
  running one pair as a minimum quantum, and `tick_budget` with one
  event left defers pair-needing executions while still serving a
  later single-event (timer/signal/settle) execution, preserving
  compensation order under chunked budgets.

- Differential-review r3 hardening: a clock observation that produced
  no durable schedule (blocked on a signal, completing a timer,
  budget-truncated, saturated signal deadline) is now persisted as a
  clock record (`N`) before the advance returns, so restart plus
  rollback cannot rewind below it; the single-writer fence compares
  the whole on-disk log byte-for-byte, catching a same-length
  in-place edit of an earlier record that length + tail-head fencing
  missed (new events were acknowledged on top of the tampered log and
  quarantined at the next reopen); retained history is capped at
  `MAX_HISTORY_PER_EXECUTION` (4096) events per execution in memory,
  replay and compaction snapshots, with `event_count()` still
  counting pruned events; `tick_budget` rotates its serving order
  across ticks and restarts so one budget-consuming execution cannot
  starve the rest, and an attempt+outcome pair is never started with
  only one event of budget left;
  compensation attempts are no longer bound by the already-passed
  workflow deadline that triggered the rollback (step timeout only);
  signal expiry identifies the exact buffered signal (expiry +
  payload in the `V` record), so expiring a stale anonymous signal no
  longer expires a live anonymous one queued ahead of it, and an
  explicit expiry of 0 is refused instead of silently meaning
  never-expires; a saturated workflow deadline persists its
  definition deadline explicitly, so keyed dedupe no longer conflicts
  with itself, snapshot deadline fields are validated for saturating
  consistency, snapshot history seq/detail are bounded, and jitter
  hashing no longer overflows (traps) at large backoffs.

- Differential-review hardening: trailing blank lines and
  invalid-UTF-8 (mid-character) torn tails now truncate like any torn
  record instead of bricking the log on the next append or making the
  acknowledged prefix unreadable; compaction snapshots are validated
  against live-path invariants (attempt budgets, in-flight targets,
  pending-signal cap, delivery-id dedupe, settle consistency) with
  count fields bounded by the record itself (a crafted history count
  could previously wrap `u64` and crash replay), and snapshots with
  more than 4096 retained signals replay instead of being rejected by
  the compaction that produced them; consumed anonymous signals are
  pruned by compaction. Definitions whose step names would collide
  forward and compensation idempotency keys (`X` compensated beside
  `X:compensate`) are refused live and on replay, forged colon-bearing
  uids are rejected, and new uids are 128-bit Blake3 instead of a
  ~60-bit modular hash. The clamped clock is recovered after reopen
  from durable schedule records (attempt records now carry the dispatch
  clock; snapshots carry a trailing clock field, older snapshots still
  replay), and rejected/deduplicated/unknown/terminal/zero-budget
  calls plus failed start appends no longer poison it forward. Signal
  redelivery with a different expiry is a conflict, not a silent no-op.

- Persistence is now a true append with a stable-storage flush
  (`SyncMode.Stable`, plus a parent-directory flush on file creation,
  mode `0600`) before acknowledgement, instead of rewriting the whole
  log per event; a torn tail is truncated from the file during `open`,
  a failed append rolls back and repairs the log, and an event that
  does not apply is never written.
- Idempotency keys identify the logical operation
  (`"<uid>:<step>"` / `"<uid>:<step>:compensate"`, uid persisted in the
  start record) instead of the attempt, so retries after an ambiguous
  failure dedupe; `start_keyed` refuses key reuse with a different
  definition or input instead of silently returning the old execution.
- Zero-duration timers and zero backoff at epoch 0 no longer collide
  with the "unscheduled" sentinel (explicit scheduled flags, persisted
  via the timer record); `next_wake()` returns `Option<u64>`; backoff
  and fire/retry times saturate instead of overflowing.


### Added

- Log format v2: monotone sequence numbers and a Blake3 hash chain on
  every record; deleted/duplicated/swapped/edited records and forged
  transitions are detected at replay. A torn tail is truncated and
  reported (`recovered_torn_bytes()`); mid-log corruption fails `open`
  with `std.Malformed` and leaves the file untouched. Pre-v2 logs replay
  as a legacy prefix and the chain continues from them.
- Single-writer fencing: `open`/append/`compact` run under an exclusive
  advisory lock and every append verifies the on-disk log still ends at
  this engine's acknowledged prefix; a second writer's appends fail
  explicitly (`is_diverged()`/`is_poisoned()`) instead of overwriting.
- Saga completeness: the failed/in-flight step is compensated when it
  declares a compensation; an exhausted compensation no longer stops
  the rest; incomplete rollback settles `.PartiallyCompensated` (never
  a false `.Compensated`), original and compensation errors are kept
  separately, compensation outputs are stored, compensation budgets are
  independent (`compensation_budget`), and `resume_compensation`
  re-arms parked compensations with a fresh budget epoch.
- Timeouts and deadlines: cooperative per-attempt deadlines passed to
  handlers (`step_timeout`, `ActivityCall.deadline_ms`), whole-workflow
  deadlines (`workflow_deadline`), signal-wait timeouts
  (`signal_step_timeout`), permanent vs retryable handler errors
  (`permanent_error`/`timeout_error`), deterministic retry jitter
  (`open_with_jitter`), persisted backoff configuration in a log
  header, clock-regression clamping, and `created_at_ms`/
  `deadline_at_ms` on executions.
- Signal delivery ids with dedupe across restarts (`signal_with_id`),
  expiring buffered signals (`signal_expiring`), refusal while
  compensating, and hard limits on steps, names, input, output, errors
  and pending signals, enforced live and on replay.
- Compaction (`compact()`/`should_compact()`): atomic durable snapshot
  rewrite preserving state, history and keyed dedupe; definition
  versions (`definition_versioned`); event budgets
  (`advance_budget`/`tick_budget`) with honest truncation/deferral;
  observability (`stats()`, `log_seq()`, `log_head()`, `log_bytes()`,
  `advance_truncated()`, `last_now_ms()`).

### Changed

- Breaking: `history_of` returns only the most recent
  `MAX_HISTORY_PER_EXECUTION` (4096) events per execution (seqs show
  the gap); `signal_expiring` with `expires_at_ms == 0` is refused;
  `tick_budget` serving order rotates instead of always starting at
  the first execution, and a single event of tick budget left after
  serving others defers the rest; appends fence on a full-log
  comparison, so append cost is O(log size) (compaction bounds it)
  instead of O(1) tail reads; an advance that observes a new clock
  may append a clock record even when blocked, so a stale second
  writer's blocked advance now fails diverged instead of returning a
  status. New record forms (`N`, exact-identity `V`, `R` with clock,
  `B` with explicit definition deadline) replay on this version and
  older forms still replay here, but logs containing the new forms
  are not readable by older versions.
- A compensation that exhausts its budget now settles
  `.PartiallyCompensated` with the original error preserved, instead of
  `.Failed` with the compensation error overwriting it.
- Cancelling after the last step completed is refused; the execution
  completes on the next `advance`.
- Signals delivered while compensating are refused instead of buffered
  forever.

- Library shape for registry listing (bloodbank): removed `entry` from the
  library manifest, declared `caps: []` (smallest true set; see manifest),
  moved the example program to the `examples/` workspace member, and pinned
  the toolchain in `workspace.blood`.

## [0.1.0] - 2026-12-31

### Added

- Durable workflow engine in pure Blood with sequential activity, timer,
  and signal steps.
- Append-only checksummed event log; opening an engine replays it through
  the same apply path used live, restoring executions, timers, buffered
  signals, retry times, and compensation progress after a crash.
- Exponential-backoff activity retries with per-step attempt budgets.
- Saga compensation in reverse completion order, with its own retries,
  on permanent step failure or cancellation.
- At-least-once attempt delivery: a crash mid-activity or
  mid-compensation re-dispatches the same attempt number and idempotency
  key after recovery.
- Idempotent keyed starts, durable FIFO signal buffering, explicit
  deterministic time inputs, and a full per-execution event history.

Tested with Blood toolchain 0.0.28.
