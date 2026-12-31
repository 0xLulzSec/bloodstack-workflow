# bloodstack-workflow

A durable workflow engine in **pure Blood Lang**: ordered steps, an
append-only event log with replay, exponential-backoff retries, saga
compensation, timers, and signals. No FFI and no dependencies — persistence
is a checksummed write-ahead log file written through the standard
filesystem layer. It is standalone: it builds on the same WAL concepts as a
persistent job queue but imports nothing.

A workflow is a list of steps:

- **activity** steps run through a caller-supplied handler and may declare
  a compensation activity for saga rollback;
- **timer** steps block for a duration;
- **signal** steps block until a named external message arrives.

Every state change is appended to the event log *before* it is applied in
memory, and opening an engine replays the log through the exact same
`apply` path used live. A completed step is therefore never re-run after a
crash. An activity attempt that started but recorded no outcome (a crash
inside the handler) is re-dispatched after recovery with the **same attempt
number and idempotency key**, so handlers can dedupe a side effect that may
already have happened: delivery is at-least-once.

## Install

Vendor the package and add it as a path dependency in `package.blood`, or:

```bash
blood pkg add github:0xLulzSec/bloodstack-workflow@v0.1.0 --name bloodstack_workflow
```

## Quick start

```blood
namespace app

pub fn main() needs { std.sys.Fs, std.sys.Stdio } fails { std.sys.IoError, std.Malformed } {
    let e = bloodstack_workflow.Engine.open_with("workflows.wal", 100, 1000)?
    let now: u64 = 10000
    let order = bloodstack_workflow.definition("order", [
        bloodstack_workflow.activity_step("reserve", "release", 3),
        bloodstack_workflow.activity_step("charge", "refund", 2),
        bloodstack_workflow.signal_step("await_payment", "paid"),
        bloodstack_workflow.timer_step("cooling_off", 60000),
        bloodstack_workflow.activity_step("ship", "", 3),
    ])
    // Keyed start is idempotent: restarting and re-starting "order-42"
    // returns the existing execution instead of creating a second one.
    let id = e.start_keyed("order-42", order, "sku-7", now)?

    // Runs reserve + charge, then blocks on the signal.
    let status = e.advance(id, now, { call =>
        if call.step == "charge" && call.attempt < 2 { .Err("gateway timeout") }
        else { .Ok("done:${call.step}") }
    })?
    // status is .WaitingRetry (charge retries at now + 100), then
    // .WaitingSignal once the charge lands.

    let _ = e.signal(id, "paid", "txn-99")?
    let _ = e.advance(id, now + 100, { call => .Ok("done:${call.step}") })?
    // Now .WaitingTimer until now + 100 + 60000; advancing then ships.
    let done = e.advance(id, now + 60100, { call => .Ok("shipped") })?
    std.sys.Stdio.write_out("completed=${done is .Completed}\n")?
}
```

Time is explicit: `start`/`advance`/`tick` take `now_ms` (milliseconds,
any epoch the caller chooses). Nothing runs in the background — the caller
drives progress with `advance`/`tick`, which makes timers, retry timing
and tests fully deterministic. Use `next_wake_ms()` to schedule the next
wake-up.

The handler receives an `ActivityCall` (`execution_id`, `step`,
`original_step`, `input`, `step_output`, `attempt`, `compensating`,
`idempotency_key`) and returns `.Ok(output)` or `.Err(message)`. An
activity's `input` is the previous step's output, or the workflow input
for the first step. A signal step's output is the signal payload; a timer
step passes the previous output through unchanged.

## API

| Call | Meaning |
|---|---|
| `Engine.open(path)` | Open or create an engine at an event-log file; replays the log. Default backoff 1s → 60s cap. |
| `Engine.open_with(path, base_ms, max_ms)` | Same, with custom retry backoff base and cap. An empty path gives a volatile in-memory engine. |
| `activity_step(name, compensate, max_attempts)` | Activity step; `compensate` names its saga compensation (`""` for none). |
| `timer_step(name, duration_ms)` | Timer step, due `duration_ms` after it is first reached. |
| `signal_step(name, signal)` | Signal step waiting for the named signal. |
| `definition(name, steps)` | A workflow definition. Valid: ≥1 step, unique non-empty step names, signal steps name a signal. |
| `e.start(def, input, now_ms) -> u64` | Start an execution; returns its id, or 0 for an invalid definition. |
| `e.start_keyed(key, def, input, now_ms) -> u64` | Idempotent start: an existing execution with `key` is returned, even after a restart. |
| `e.advance(id, now_ms, handler) -> Status` | Drive one execution until it blocks or terminates. `.Unknown` for an unknown id. |
| `e.tick(now_ms, handler) -> TickStats` | Advance every non-terminal execution; counts completed/failed/compensated/cancelled/blocked. |
| `e.signal(id, name, payload) -> bool` | Deliver a signal (buffered durably, consumed FIFO). False if unknown/terminal. Does not advance. |
| `e.cancel(id) -> bool` | Request cancellation; compensations run on the next `advance`. False if unknown/terminal/already compensating. |
| `e.execution(id) -> Option<Execution>` / `e.executions()` | Inspect executions. |
| `e.history_of(id) -> Vec<Event>` / `e.event_count()` | The execution's event history (`seq`, `kind`, `detail`), identical after replay. |
| `e.active_count()` | Non-terminal executions. |
| `backoff_ms(base, max, attempt) -> u64` | Retry delay for a 1-based attempt: base, 2×base, 4×base, … capped. |

`Status` is one of `.Running`, `.WaitingTimer`, `.WaitingSignal`,
`.WaitingRetry`, `.Compensating`, `.Completed`, `.Failed`, `.Compensated`,
`.Cancelled`, `.Unknown`. An `Execution` exposes `id`, `definition`,
`input`, `output` (most recent step output), `error`, plus `status_at(now)`,
`current_step()`, `step_output(name)`, `attempts_of(name)`,
`compensated_steps()` (in the order compensations ran),
`pending_signals(name)`, `next_wake_ms()` and `is_terminal()`.

## Semantics

- **Retries.** A failed activity attempt retries after
  `backoff_ms(base, max, attempt)` until `max_attempts` total attempts,
  then the step fails permanently.
- **Saga compensation.** On permanent failure (or cancellation), the
  compensations of completed activity steps run in reverse completion
  order. Each compensation gets the same attempt budget as its step and
  the same backoff; a compensation that exhausts its budget ends the
  execution `.Failed` with the compensation error. Otherwise the execution
  ends `.Compensated` (or `.Cancelled`; `.Failed` when there was nothing
  to compensate). The handler sees compensations with `compensating=true`,
  `step` set to the compensation name, `original_step` and `step_output`
  identifying what is being undone.
- **Timers** are scheduled when first reached and persisted as an absolute
  fire time, so a restart neither loses nor extends them.
- **Signals** may arrive before or after the waiting step is reached; they
  are buffered in the log and consumed in arrival order per name. Signals
  for other names stay buffered.
- **Crash recovery.** Reopening replays the log: completed steps, consumed
  signals, scheduled timers, retry times, buffered signals and compensation
  progress are all restored, and the step plan itself is persisted in the
  start event, so definitions never need re-registering. An attempt with a
  start event but no outcome is re-dispatched with the same attempt number
  and `idempotency_key` (`"<id>:<step>:<attempt>"`, or
  `"<id>:<step>:compensate:<attempt>"` for compensations).

## How persistence works

Every event appends one tab-separated, `%`-escaped, checksummed record to
the log before the in-memory state changes, so a failed write leaves the
engine untouched:

```text
B  <id> <key> <definition> <input> <now> <n> (<kind> <name> <compensate> <max> <timer> <signal>)*n
A  <id> <step> <attempt>            activity attempt started
C  <id> <step> <output>             step completed (activity/timer/signal)
F  <id> <step> <error> <retry_at>   attempt failed, retry scheduled
X  <id> <step> <error>              step failed permanently, compensating
T  <id> <step> <fire_at>            timer scheduled
G  <id> <signal> <payload>          signal received (buffered)
U  <id>                             cancel requested
Q  <id> <step> <attempt>            compensation attempt started
K  <id> <step> <output>             compensation completed
Y  <id> <step> <error> <retry_at>   compensation attempt failed, retry scheduled
Z  <id> <step> <error>              compensation exhausted (terminal Failed)
E  <id> <output>                    execution completed
D  <id> <status_code> <error>       compensation settled (Failed/Compensated/Cancelled)
```

Replay stops at the first record whose checksum does not verify or that
does not apply, so a torn final write from a crash is dropped and the
engine recovers to the last complete event; the torn tail is truncated
from the log, keeping later appends readable. Execution ids are never
reused, including across restarts.

Each append persists the whole log file, which keeps the format simple and
the recovery story exact; the log is the history and is retained in full
(there is no compaction). One `Engine` instance per log file at a time:
concurrent writers to the same file are not coordinated. Steps run
sequentially — there are no parallel branches — and handlers run
synchronously inside `advance`/`tick` on the caller's thread.

## Example

```bash
cd examples && blood run
```

Runs an order workflow that blocks on a signal, reopens the engine from
its event log mid-flight, completes after the timer, then runs a second
order whose charge fails permanently and is compensated. Delete
`bloodstack-workflow.wal` to replay the demo from scratch (keyed starts
make a second run resume the finished executions instead):

```text
order 1 after charge: waiting_signal=true
after signal+restart: waiting_timer=true
order completed=true output=shipped events=12
failing order compensated=true undone=reserve error=card declined
```

## Tests

```bash
blood test
```

22 tests cover the happy path with output chaining, invalid definitions,
retry backoff timing, reverse-order saga compensation, compensation
retries and exhaustion, timers and signals (including early buffering and
FIFO consumption), cancellation, keyed-start deduplication, escaping,
`tick`, and crash-replay simulations: reopening between steps, a crash
mid-activity and mid-compensation (attempt-started event with no outcome),
a crash after the final step, torn/corrupt log tails, and history
identity across replay. Tested with Blood toolchain 0.0.28.

## License

MIT — see [LICENSE](LICENSE).
