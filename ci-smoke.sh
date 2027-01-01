#!/usr/bin/env bash
# CI smoke for bloodstack-workflow: example output verbatim, and a clean
# consumer package running the README quick-start snippet
# verbatim through a path dependency.
# No CLI ships in examples/ (it is a runnable example program, not
# a CLI), so there are no CLI exit codes to pin beyond the
# example's own exit 0. The example writes bloodstack-workflow.wal
# in its cwd and a second run resumes the finished executions
# (README "Example"), so it runs from a clean copy under $TMP:
# repeatable, and no .wal is left in the package tree.
set -u
export PATH="$HOME/.blood/bin:$PATH"
BLOOD_BIN="${BLOOD_BIN:-blood}"
cd "$(dirname "$0")" || exit 1
TMP="$(mktemp -d /tmp/bloodstack-workflow-smoke.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
fails=0
expect_rc() { # wanted label command...
  local want="$1" label="$2"; shift 2
  "$@" > "$TMP/out.txt" 2> "$TMP/err.txt"
  local rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "SMOKE FAIL: $label: exit $rc, want $want"
    cat "$TMP/out.txt" "$TMP/err.txt"
    fails=$((fails+1))
  else
    echo "ok: $label (exit $rc)"
  fi
}

# README example, verbatim output (README "Example" section).
cp -r "$PWD" "$TMP/bloodstack-workflow"
run_example() { (cd "$TMP/bloodstack-workflow/examples" && timeout 300 "$BLOOD_BIN" run); }
expect_rc 0 "example blood run" run_example
cat > "$TMP/expected-example.txt" <<'EOF'
order 1 after charge: waiting_signal=true
after signal+restart: waiting_timer=true
order completed=true output=shipped events=12
failing order compensated=true undone=charge,reserve error=card declined
EOF
diff -u "$TMP/expected-example.txt" "$TMP/out.txt" \
  || { echo "SMOKE FAIL: example output drifted from README"; fails=$((fails+1)); }

# Clean consumer: fresh package, path dependency on this library,
# README quick-start snippet verbatim as its main.
mkdir -p "$TMP/ws/consumer"
cp -r "$PWD" "$TMP/ws/bloodstack-workflow"
cat > "$TMP/ws/workspace.blood" <<'EOF'
Workspace {
    members: ["consumer", "bloodstack-workflow"]
    toolchain: "0.0.29"
}
EOF
cat > "$TMP/ws/consumer/package.blood" <<'EOF'
Package {
    name: "workflow_consumer"
    version: "0.1.0"
    entry: "app.main"
    caps: [.Fs, .Stdio]
    deps: [
        Dep { name: "bloodstack_workflow", source: .Path { path: "../bloodstack-workflow" }, caps: [] }
    ]
}
EOF
cat > "$TMP/ws/consumer/main.blood" <<'EOF'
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
EOF
run_consumer() { (cd "$TMP/ws/consumer" && timeout 300 "$BLOOD_BIN" run); }
expect_rc 0 "clean consumer blood run" run_consumer
grep -qx 'completed=true' "$TMP/out.txt" \
  || { echo "SMOKE FAIL: consumer quick-start output"; cat "$TMP/out.txt"; fails=$((fails+1)); }

echo "workflow smoke: $fails failure(s)"
[ "$fails" -eq 0 ]
