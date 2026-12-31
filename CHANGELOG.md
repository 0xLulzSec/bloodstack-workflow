# Changelog

All notable changes to this package are documented in this file.
The format follows Keep a Changelog, and versions follow semantic versioning.

## [Unreleased]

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
