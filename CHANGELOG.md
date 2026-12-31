# Changelog

All notable changes to this package are documented in this file.
The format follows Keep a Changelog, and versions follow semantic versioning.

## [Unreleased]

### Fixed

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
