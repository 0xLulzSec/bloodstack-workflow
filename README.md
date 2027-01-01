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

Every state change is one record appended to the event log and flushed to
stable storage (`SyncMode.Stable`, plus a parent-directory flush when the
file is first created) before it is acknowledged, and opening an engine
replays the log through the exact same `apply` path used live. Records
carry a monotone sequence number and a Blake3 hash chain, so deleting,
duplicating, swapping or editing any record is detected on replay: a torn
final record is truncated (and reported via `recovered_torn_bytes()`),
while corruption with records after it fails `open` with `std.Malformed`
and leaves the file untouched for quarantine. A completed step is
therefore never re-run after a crash. An activity attempt that
started but recorded no outcome (a crash inside the handler) is
re-dispatched after recovery with the **same attempt number**, and the
**idempotency key identifies the logical operation**
(`"<uid>:<step>"`, `"<uid>:<step>:compensate"`), so it is identical across
ordinary retries too: a handler that dedupes on the key suppresses a side
effect that landed before an ambiguous failure such as a gateway timeout
reported as `.Err`. Delivery is at-least-once. The `uid` is persisted in
the start record and derived from the execution id, key, definition and
input, so an id reused after a torn start record still yields a different
key whenever the workflow or input differs. The uid is a 128-bit
Blake3 hash (`wf-<32 hex>`) of that identity, and a definition whose
step names would make two keys identical — a compensated step `X`
beside a step literally named `X:compensate` — is invalid, since the
forward key of the latter would equal the compensation key of the
former.

## Install

No release tag exists yet for this package (local development version 0.1.2), so there is no pinned `blood pkg add github:…@vX.Y.Z` install to copy today. Clone the repository next to your project and vendor it as a path dependency in `package.blood`:

```blood
Dep { name: "bloodstack_workflow", source: .Path { path: "../bloodstack-workflow" }, caps: [] }
```

Path dependencies must be workspace members: put a `workspace.blood`
at the common ancestor of your project and the clone, declaring both
(a bare `../bloodstack-workflow` path dependency without it is refused by the
toolchain):

```blood
Workspace {
    members: ["app", "bloodstack-workflow"]
    toolchain: "0.0.29"
}
```

That is, `app/` (your project; replace `app` with its directory name)
sits next to `bloodstack-workflow/` under that ancestor, and the `Dep` above goes in
`app/package.blood`. If your layout differs, adjust the member names
and the `Dep` path together so both still resolve to workspace members.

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
any epoch the caller chooses — epoch 0 included: a zero-duration timer or
zero backoff at `now_ms = 0` is due immediately, not "unscheduled"). A
`now_ms` earlier than one the engine has already seen is clamped to it,
so clock regression never rewinds a schedule. The clamped clock is
durable: schedule records carry or imply it (attempt dispatch times,
timer/signal/retry schedules, compaction snapshots), and an advance
whose observation no schedule record captured — blocked on a signal,
completing a timer, truncated by budget — appends a clock record
before returning, so a restart plus clock rollback cannot rewind
below any clock an advance actually observed. Calls that do no work —
a deduplicated or conflicting keyed start, an
unknown/terminal/zero-budget `advance`, a failed start append — do not
move the clamped clock at all and write nothing. Nothing runs in the
background — the caller drives progress with `advance`/`tick`, which
makes timers, retry timing and tests fully deterministic. Use
`next_wake()` (`Option<u64>`, so `.Some(0)` is distinct from no
time-based wake-up; it covers retries, timers, signal deadlines and the
workflow deadline) to schedule the next wake-up (a signal step with a matching signal already buffered
reports no wait-deadline wake — advance can consume it now; the
workflow deadline still wakes); fire and retry times
saturate at `u64` max instead of wrapping.

The handler receives an `ActivityCall` (`execution_id`, `step`,
`original_step`, `input`, `step_output`, `attempt`, `compensating`,
`idempotency_key`, `deadline_ms`) and returns `.Ok(output)` or
`.Err(message)`. `.Err(permanent_error("..."))` fails without consuming
further retries; `.Err(timeout_error("..."))` marks a cooperative
deadline overrun and stays retryable. Handlers run synchronously and
cannot be preempted, so timeouts are cooperative: `deadline_ms` is the
absolute deadline for the attempt (step timeout and/or workflow
deadline, 0 for none) for the handler to honour. An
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
| `definition(name, steps)` | A workflow definition. Valid: ≥1 step, unique non-empty step names, signal steps name a signal, no step name collides with another step's compensation idempotency key. |
| `e.start(def, input, now_ms) -> u64` | Start an execution; returns its id, or 0 for an invalid definition. |
| `e.start_keyed(key, def, input, now_ms) -> u64` | Idempotent start: an existing execution with `key` and the same definition/input is returned, even after a restart; reusing the key with a different definition or input returns 0 and writes nothing. |
| `e.advance(id, now_ms, handler) -> Status` | Drive one execution until it blocks or terminates. `.Unknown` for an unknown id. |
| `e.tick(now_ms, handler) -> TickStats` | Advance every non-terminal execution; counts completed/failed/compensated/cancelled/blocked. |
| `e.signal(id, name, payload) -> bool` | Deliver a signal (buffered durably, consumed FIFO). False if unknown/terminal. Does not advance. |
| `e.cancel(id) -> bool` | Request cancellation; compensations run on the next `advance`. False if unknown/terminal/already compensating. |
| `e.execution(id) -> Option<Execution>` / `e.executions()` | Inspect executions. |
| `e.history_of(id) -> Vec<Event>` / `e.event_count()` / `e.retained_event_count()` | Retained event history (`seq`, `kind`, `detail`): the most recent `MAX_HISTORY_PER_EXECUTION` (4096) events per execution, identical after replay. `event_count()` counts every event ever recorded, including pruned ones. |
| `e.active_count()` | Non-terminal executions. |
| `Engine.open_with_jitter(path, base, max, jitter)` | Like `open_with`, with deterministic retry jitter in `[0, delay/4]`. |
| `definition_versioned(name, version, steps)` / `workflow_deadline(def, ms)` | Definition with a persisted version / whole-workflow deadline (passing it starts compensation). |
| `compensation_budget(step, n)` / `step_timeout(step, ms)` / `signal_step_timeout(name, signal, ms)` | Independent compensation budget, cooperative activity timeout, signal-wait timeout. |
| `e.signal_with_id(id, delivery_id, name, payload)` / `e.signal_expiring(id, delivery_id, name, payload, expires_at)` | Idempotent signal delivery (dedupe by delivery id across restarts); expiring buffered signals are skipped, not consumed. |
| `e.resume_compensation(id, now, handler)` | Re-arm exhausted compensations with a fresh budget and drive them; retrying after a crash between the resume record and driving drives them (no second resume record). |
| `e.advance_budget(id, now, handler, max_events)` / `e.tick_budget(now, handler, max_events)` | Bounded progress; truncation/deferral is reported, never silent. |
| `e.compact()` / `e.should_compact()` | Atomically rewrite the log as header + per-execution snapshots (state and history preserved). |
| `e.stats()` / `e.log_seq()` / `e.log_head()` / `e.log_bytes()` / `e.recovered_torn_bytes()` / `e.is_poisoned()` / `e.is_diverged()` / `e.advance_truncated()` / `e.last_now_ms()` | Observability: counts, chain position, torn-tail recovery, writer-fence state. |
| `backoff_ms(base, max, attempt) -> u64` | Retry delay for a 1-based attempt: base, 2×base, 4×base, … capped. |

`Status` is one of `.Running`, `.WaitingTimer`, `.WaitingSignal`,
`.WaitingRetry`, `.Compensating`, `.Completed`, `.Failed`, `.Compensated`,
`.Cancelled`, `.PartiallyCompensated`, `.Unknown`. An `Execution` exposes
`id`, `uid`, `definition`, `definition_version`, `input`, `output` (most
recent step output), `error` (original failure), `compensation_error`,
`partial_compensation`, `created_at_ms`, `deadline_at_ms`,
`deadline_exceeded`, plus `status_at(now)`, `current_step()`,
`step_output(name)`, `compensation_output(name)`, `attempts_of(name)`,
`compensation_attempts_of(name)`, `compensated_steps()` (in the order
compensations ran), `pending_signals(name)`, `next_wake()` /
`next_wake_ms()` and `is_terminal()`.

## Semantics

- **Retries.** A failed activity attempt retries after
  `backoff_ms(base, max, attempt)` (plus optional deterministic jitter)
  until `max_attempts` total attempts, then the step fails permanently.
  The backoff configuration is persisted in the log header, so reopening
  with different arguments never changes a promised schedule.
- **Saga compensation.** On permanent failure, cancellation, signal
  timeout or workflow deadline, compensations run in reverse order —
  including the failed/in-flight step itself when it declares one (its
  last attempt may have landed a partial side effect). Each compensation
  has its own attempt budget (`compensation_budget`, defaulting to the
  step's) and the same backoff. A compensation that exhausts its budget
  does not stop the rest: the execution settles
  `.PartiallyCompensated` — also when a completed step declared no
  compensation — with the original error and `compensation_error` kept
  separately, and `resume_compensation` re-arms the parked
  compensations with a fresh budget (attempt numbering restarts, the
  idempotency key does not: dedupe compensations on the key, never on
  the attempt, so an ambiguous failure, a crash re-dispatch and a
  resume all apply the side effect once; retrying
  `resume_compensation` after a crash between its record and
  driving drives the re-armed compensations rather than reporting
  `.Compensating` without calling the handler). Otherwise the execution ends
  `.Compensated` (or `.Cancelled`; `.Failed` when there was nothing to
  compensate). Cancelling after the last step completed is refused.
  The handler sees compensations with `compensating=true`, `step` set to
  the compensation name, `original_step` and `step_output` identifying
  what is being undone; compensation outputs are kept
  (`compensation_output(name)`). A compensation attempt's
  `deadline_ms` is bound only by the step timeout, never by the
  workflow deadline, which may already have passed — it is what
  triggered the rollback.
- **Timers** are scheduled when first reached and persisted as an absolute
  fire time, so a restart neither loses nor extends them.
- **Signals** may arrive before or after the waiting step is reached; they
  are buffered in the log and consumed in arrival order per name. Signals
  for other names stay buffered. `signal_with_id` deduplicates producer
  retries by delivery id (conflicting reuse — different name, payload
  or expiry — is refused), expiring signals
  are skipped instead of consumed (at or after `expires_at_ms`; one
  millisecond before, they are still consumable; an explicit expiry
  of 0 is refused rather than silently meaning never-expires, and
  expiry identifies the exact buffered signal, anonymous ones
  included), and new signals are refused while
  compensating or terminal — but an exact redelivery of an
  already-landed delivery id is still a no-op success then, so a
  producer retrying an ambiguous delivery is not told it failed. Consumed signals with a delivery id
  are retained as dedupe tombstones; consumed anonymous signals
  carry no dedupe identity and are pruned from memory amortized
  (and at compaction/replay), so an anonymous expire/consume
  cycle does not retain every payload for the life of the engine.
  Hard limits (`MAX_STEPS`, `MAX_NAME_BYTES`,
  `MAX_INPUT_BYTES`, `MAX_OUTPUT_BYTES`, `MAX_ERROR_BYTES`,
  `MAX_SIGNAL_PAYLOAD_BYTES`, `MAX_PENDING_SIGNALS`,
  `MAX_HISTORY_PER_EXECUTION`, `MAX_TERMINAL_RETAINED`,
  `MAX_ACTIVE_EXECUTIONS` (4096 active executions; a keyed dedupe
  hit still answers at the cap), `MAX_ATTEMPTS` (100000 per step /
  compensation budget), `MAX_RETAINED_SIGNALS` (16384 retained
  signal messages per execution, dedupe tombstones included) and
  `MAX_LOG_BYTES` (256 MiB whole log; appends past it fail until
  `compact()` shrinks the log)) are enforced live and on replay.
- **Crash recovery.** Reopening replays the log: completed steps, consumed
  signals, scheduled timers, retry times, buffered signals and compensation
  progress are all restored, and the step plan itself is persisted in the
  start event, so definitions never need re-registering. An attempt with a
  start event but no outcome is re-dispatched with the same attempt number
  and the same `idempotency_key` (`"<uid>:<step>"`, or
  `"<uid>:<step>:compensate"` for compensations) it would have carried on
  any retry.

- **Budgets and fairness.** `advance_budget` records at most
  `max_events` history events and never overshoots; an attempt and
  its outcome are an atomic pair, never started with only one event
  of budget left, so a budget of 1 records no pair at all (the
  handler is not called, truncation is reported) while single-event
  transitions (timer, signal, settle) still fit. `tick_budget`
  shares its budget across executions in rotating order: each tick
  starts after the execution the previous tick last served
  (recovered on open from the newest history event), so one
  execution consuming the whole budget cannot starve the rest tick
  after tick, including across restarts between ticks; with one
  event left, a pair-needing execution is deferred while a later
  single-event execution is still served. Deferred executions are
  counted in `TickStats.deferred`.
- **Terminal retention.** At most `MAX_TERMINAL_RETAINED` (1024)
  non-resumable settled executions are retained — the most recently
  settled, with their history and keyed dedupe — in memory, on
  replay and in compaction snapshots; older settled executions and
  their retained history are pruned (`execution(id)` returns
  `.None`, `history_of(id)` is empty, `stats()` counts retained
  executions only, `event_count()` still counts every event).
  Active executions and settled executions with a parked,
  resumable compensation are never pruned. Reusing a pruned
  execution's key starts a fresh execution with a new id and uid.

## How persistence works

Every event appends one tab-separated, `%`-escaped record to the log — a
true append, never a rewrite of earlier records — and flushes it to
stable storage (`SyncMode.Stable`; the parent directory is flushed too
when the append creates the file, which is created mode `0600`) before
the change is acknowledged. The log path is never followed through a
symlink and never read or written as a non-regular file: reads are
capped and no-follow, appends and torn-tail truncates open no-follow
and verify kind, exact length, link count and 0600-class permissions
by fstat before writing, so a log path swapped for a symlink to
another file is refused instead of appending to or truncating that
file. A pre-existing group/other-accessible log is refused for
appends until tightened to `0600` or compacted (compaction rewrites
it `0600`); reads and compaction still work. Start and snapshot
records must carry the uid their exact id/key/definition/input
mints — a grafted or oversized uid is corruption (legacy
`legacy-<id>` identities still replay). Each record ends with a chain tag
`#2.<seq>.<prev>.<digest>` (Blake3 over prev+seq+body, 128-bit
truncated). An event that does not apply is never written, and a failed
append rolls the in-memory state back and repairs the file to the last
acknowledged prefix, so a failed write leaves engine and log unchanged
(if repair is impossible the engine refuses further appends until
reopened, rather than writing after a torn record):

```text
H  <base_backoff> <max_backoff> <jitter>   persisted engine configuration
B  <id> <key> <definition> <input> <now> <n> (<kind> <name> <compensate> <max> <timer> <signal> <comp_max> <timeout> <signal_timeout>)*n <uid> <deadline_at> <version> <def_deadline>
A  <id> <step> <attempt> <now>      activity attempt started
C  <id> <step> <output>             step completed (activity/timer/signal)
F  <id> <step> <error> <retry_at>   attempt failed, retry scheduled
X  <id> <step> <error> <reason>     step failed permanently, compensating
T  <id> <step> <fire_at>            timer scheduled
W  <id> <step> <deadline_at>        signal-wait deadline scheduled
G  <id> <signal> <payload> <delivery_id> <expires_at>   signal received
V  <id> <signal> <delivery_id> <expires_at> <payload>   buffered signal expired (exact signal)
U  <id> <reason>                    cancel requested / deadline exceeded
Q  <id> <step> <attempt> <now>      compensation attempt started
K  <id> <step> <output>             compensation completed
Y  <id> <step> <error> <retry_at>   compensation attempt failed, retry scheduled
Z  <id> <step> <error> <reason>     compensation exhausted (parked for resume)
R  <id> <now>                       compensation resumed, fresh budget epoch
N  0 <now>                          durable clock observation (no history event)
E  <id> <output>                    execution completed
D  <id> <status_code> <error>       compensation settled
S  <id> ...                         compaction snapshot (state + history)
```

Replay validates the chain and every transition strictly (unknown ops,
illegal transitions, out-of-order compensations, premature settles and
over-limit payloads are all corruption). A torn final append from a
crash or power loss loses only the unacknowledged tail: it is truncated
from the file during `open` and reported by `recovered_torn_bytes()`.
That includes a tail cut mid-character (invalid UTF-8 is decoded per
line, never allowed to make the acknowledged prefix unreadable) and
trailing blank lines, which are truncated rather than accepted into
the prefix where the next append would brick the log. Compaction
snapshots are validated against the live-path invariants (attempt
budgets, in-flight targets, pending-signal cap, delivery-id dedupe,
settle-state consistency, count fields bounded by the record itself),
so an impossible snapshot is corruption, not a stuck execution;
consumed signals without a delivery id are pruned by compaction
(in the snapshot and in the live engine alike),
while pending signals and dedupe identities are retained.
Corruption with further records after it is mid-log corruption: `open`
fails with `std.Malformed` and leaves the file untouched for quarantine
instead of silently dropping the valid suffix. Pre-v2 logs (djb2
checksum, no seq/chain, 6-field steps, optional uid) still replay as a
legacy prefix and the chain continues from them; start records without
a `uid` replay with a `legacy-<id>` uid. Execution ids are never reused
while their start record is in the log; if a start record itself was
torn away before acknowledgement its id may be reused, but the uid (and
therefore every idempotency key) still differs whenever key, definition
or input differs. Durability of an acknowledged event rests on the
`std.sys.Fs` layer honouring its sync contract — the host filesystem
does; a volatile layer such as `MemFs` cannot survive power loss.

**Single writer.** The log path must be a regular file: a symlink,
directory, FIFO or device there is refused at `open` (point the
engine at the real file, not a link to it), and a non-regular file
swapped in after open is fenced as divergence on append/`compact`
rather than written through. `open`, every append and `compact` run under an
exclusive advisory lock (sentinel `.<leaf>.lock` beside the log), and
every append fences on the on-disk log being byte-for-byte this
engine's acknowledged prefix. A length + tail-head check would miss a
same-length in-place edit of an earlier record (same inode,
timestamps restorable), acknowledging new events on top of a tampered
log that only fails at the next reopen; the fence therefore compares
the whole file, so a durable append costs O(log size) and compaction
is what bounds that cost. Everything else on the append path is
indexed in memory (execution id/key/uid maps, per-execution history
buckets, an undo journal instead of a full-state clone, a
settle-order heap for terminal-retention pruning, and per-execution
signal indexes — delivery-id map, pending counter and per-name FIFO
queues holding exactly the names with pending signals — so retained
consumed-signal dedupe tombstones are never
rescanned or recloned per delivery, consumption, expiry or status
check, and the fence compares the on-disk bytes against the
acknowledged log without copying it), so find, note, start dedupe,
signal delivery and rollback
are O(1) amortized in the number of executions, retained events and
retained signal tombstones; the indexes are rebuilt by replay
and never persisted, so the WAL format is unchanged. A
second engine on the same file is a snapshot whose writes fail
explicitly once the first writer has appended (`is_diverged()` /
`is_poisoned()`), instead of overwriting events or re-running steps;
reopen to take over after the previous writer stops or crashes.

**Compaction.** `compact()` atomically and durably rewrites the log as
the header plus one snapshot record per execution carrying full state
and retained history (at most `MAX_HISTORY_PER_EXECUTION` events per
execution; temp file mode `0600`, stable flush, rename, directory
flush); a crash mid-compaction leaves either the old or the new log,
both valid, and appends chain from the snapshot head. Repeating
`compact()` is byte-identical; a `compact` that cannot take the
writer lock with no log file on disk (e.g. a missing parent
directory) fails retryably without poisoning the engine, exactly
like a failed append. Only retained
executions are snapshotted (active and resumable always, plus the
most recently settled `MAX_TERMINAL_RETAINED` others), so compaction
bounds execution count as well as per-event overhead. Payloads are
stored plaintext in the log (mode `0600`); encrypt at rest outside the
engine if inputs/outputs are sensitive. Steps run sequentially — there
are no parallel branches — and handlers run synchronously inside
`advance`/`tick` on the caller's thread (use `advance_budget` /
`tick_budget` to bound how much one execution can do per call).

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
failing order compensated=true undone=charge,reserve error=card declined
```

## Tests

```bash
blood test
```

126 tests cover the happy path with output chaining, invalid definitions,
retry backoff timing, reverse-order saga compensation (including the
failed/in-flight step itself), compensation retries, exhaustion,
partial settlement and resume, independent compensation budgets,
timers, signal timeouts, workflow deadlines, permanent/timeout handler
errors, signals (early buffering, FIFO, delivery-id dedupe, expiry,
limits, refusal while compensating), cancellation, keyed-start
deduplication and key/version conflicts, escaping, `tick` and event
budgets, deterministic jitter, persisted backoff configuration, clock
regression clamping, single-writer fencing, hash-chain tamper
detection (deleted/swapped/duplicated/edited records, forged
transitions, premature settles), compaction (including legacy-log
migration), thousand-event replay, and crash-replay simulations:
reopening between steps, a crash mid-activity and mid-compensation
(attempt-started event with no outcome), a crash after the final step,
torn/corrupt log tails (including ASCII and multibyte tails torn at
every byte offset, trailing blank lines, invalid-UTF-8 tails, blank
lines mid-log and duplicated final records), snapshot validation
(impossible compensation state, pending-cap/dedupe bypass, history
count overflow, more than 4096 retained signals), clock poisoning by
rejected calls and clock recovery across restart plus rollback,
idempotency-key collision definitions,
failed-append rollback, zero timer/backoff at epoch 0, saturating
backoff/fire times, idempotency-key stability across retries, legacy
start records, and history identity across replay and compaction.
The r3 differential wave adds: clock observations without a schedule
persisting across reopen (including saturated signal deadlines and
forged clock records), same-length in-place tamper fencing on append
and compact, the retained-history cap across snapshots, tick-budget
rotation fairness across ticks and restarts (with the atomic
attempt+outcome budget pair), a deduping compensation handler
applying its side effect once across ambiguous failure, crash
re-dispatch and resume, compensation deadlines independent of the
passed workflow deadline, exact anonymous-signal expiry with its
at-or-after boundary and zero-expiry refusal, and deadline overflow
saturation with saturated-deadline keyed dedupe. The r4 wave adds:
bounded terminal retention by settle order (active/resumable exempt,
pruned-key restart with a fresh uid, forged records for pruned
executions rejected, identical retained set across compaction and
replay), budget-of-1 never overshooting an attempt+outcome pair
(activity or compensation, handler not called) while a later
single-event timer execution still progresses in the same tick, and
stale-engine compaction fencing. The r8 differential wave
(fsync/atomicity/idempotency/timer residual) adds: exact signal
redelivery as a no-op after terminal/compensating, resume-retry
driving after a crash between the resume record and advance,
symlink log paths refused at open and crafted symlink swaps fenced
on append and compaction, missing-parent compaction as a retryable
failure, `next_wake` with a buffered matching signal, and
byte-identical repeated compaction with header-only log recovery.
Tested with Blood toolchain 0.0.29. The audit-hardening wave adds: capped no-follow log reads and appends (symlink/FIFO/device swap refused, group/other-accessible logs refused for append), active/attempt/retained-signal caps, forged-uid recomputation, the crafted-percent unescape trap, header-only-first and canonical-number replay, viral sequence numbers, u64-max execution ids, signal-expiry records while compensating, snapshot history-seq saturation, and clock saturation near u64 max.

## Limits

What this engine does not do, stated plainly:

- **One writer, one file, one filesystem.** There is no replication,
  failover or multi-process coordination beyond the advisory lock and
  the byte-for-byte append fence: a second engine on the same log is a
  snapshot whose writes fail as diverged once the first writer appends.
  The parent directory is trusted — only the final path component is
  opened no-follow, so the log directory (which also holds the lock
  sentinel and the compaction temp file) must be writable only by the
  owner. Permission/link-count checks apply where the filesystem
  reports them; a volatile layer such as `MemFs` reports mode 0 and
  cannot survive power loss. Durability of an acknowledged event rests
  on the `std.sys.Fs` sync contract being honoured by the host
  filesystem; a torn final record is truncated on open, and mid-log
  corruption fails `open` with the file left untouched.
- **The hash chain is tamper-evidence, not authentication.** The
  128-bit truncated Blake3 chain (and uid recomputation) detects
  deletion, duplication, reordering, editing and identity grafting,
  but it is unkeyed: anyone who can write the log file can forge
  records the live path could have produced, including far-future
  clock/schedule records that pin the clamped clock forward. Protect
  the file (mode `0600`, owner-only directory) or add external
  signing/MAC if the writer is not trusted. Pre-v2 legacy records use
  a djb2 checksum and replay only as a prefix before the first v2
  record; they are weaker still. Payloads are plaintext in the log —
  encrypt at rest outside the engine if inputs/outputs are sensitive.
  There is no built-in authorization: any caller with the engine can
  start, signal, cancel or compact.
- **At-least-once, sequential, caller-driven.** Steps run one at a
  time (no parallel branches), handlers run synchronously on the
  caller's thread and cannot be preempted (timeouts are cooperative),
  and nothing runs in the background: timers, retries and signal
  expiry are only evaluated when the caller drives `advance`/`tick`
  with a `now_ms`. A crash inside a handler re-dispatches the same
  attempt, so handlers must dedupe on `idempotency_key`. Time is the
  caller's epoch, clamped monotone; fire/retry/deadline times saturate
  at `u64` max rather than wrapping, so a clock at `u64` max makes
  saturated timers and deadlines due.
- **Hard caps, enforced live and on replay.** At most 4096 active
  executions (`MAX_ACTIVE_EXECUTIONS`; keyed dedupe still answers at
  the cap), 1024 steps, 256-byte names/keys/delivery ids, 1 MiB
  input/output, 64 KiB errors and signal payloads, 100000 attempts per
  step/compensation budget, 1024 pending signals and 16384 retained
  signal messages per execution (`MAX_RETAINED_SIGNALS`, consumed
  delivery-id tombstones included — compaction prunes consumed
  anonymous signals only, so an execution that has retained 16384
  identified deliveries refuses new signals rather than dropping
  dedupe identity), 4096 retained history events per execution, 1024
  retained settled executions (older ones are pruned: `execution(id)`
  is `.None`, history is gone, and reusing a pruned key starts fresh),
  and a 256 MiB log (`MAX_LOG_BYTES`; appends past it fail until
  `compact()` shrinks the log). A log written before these caps — or
  with a header that is not the first record, non-canonical numbers,
  or an execution id of `u64` max — is rejected/truncated as corrupt
  on replay rather than silently accepted; mid-log, the file is left
  untouched for operator repair.
- **Cost shape.** Replay is O(log size) and every durable append
  fences by comparing the whole acknowledged log, so an append costs
  O(log size); compaction is what bounds both. `log_seq()` restarts
  from the snapshot after compaction (it is a chain position, not a
  globally monotone counter), while history/event counts keep
  counting across compaction. Handler outputs over the limit fail the
  step permanently and handler errors are truncated to 64 KiB;
  anonymous signals carry no dedupe identity, and delivery-id dedupe
  lasts only while the execution (and its tombstones) is retained.

## License

MIT — see [LICENSE](LICENSE).
