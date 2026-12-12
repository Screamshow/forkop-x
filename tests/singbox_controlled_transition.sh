#!/bin/sh
set -eu

# Stateful OpenWrt fixture for the stop -> exact-PID-exit -> start contract.
# The helper uses real /proc start ticks. Fake ubus/executable paths/init.d model only
# the Forkop-owned service boundary, so no user process is ever touched.

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
STATE="${FORKOP_STATE_UC:-$ROOT/forkop/files/usr/lib/service/state.uc}"
LIB="${FORKOP_LIB:-$ROOT/forkop/files/usr/lib}"
LIFECYCLE="$ROOT/forkop/files/usr/lib/service/lifecycle.uc"
UPDATES="$ROOT/forkop/files/usr/lib/components/updates.uc"
WORK="$(mktemp -d)"
managed_pid=""
extra_pid=""
new_pid=""

fail() { echo "FAIL: $*" >&2; exit 1; }
cleanup() {
  for pid in "$managed_pid" "$extra_pid" "$new_pid"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# Every managed config transition stops and proves old-runtime exit before it
# publishes config.json. This covers normal/pending list reload, subscriptions,
# DNS fallback/restore, and full/manual restart.
grep -Fq 'controlled_replace_managed_sing_box_runtime(timeout)' "$STATE" ||
  fail "managed config reload is not routed through the controlled replacement"
! grep -Fq '[ "/etc/init.d/sing-box", "reload" ]' "$STATE" ||
  fail "state module retains an unsafe direct Xrust reload"
grep -Fq '"start-managed-sing-box-runtime"' "$LIFECYCLE" ||
  fail "lifecycle start does not verify a sole managed runtime"
grep -Fq '"stop-managed-sing-box-runtime"' "$LIFECYCLE" ||
  fail "full/manual restart does not wait for exact managed runtime exit"
! grep -Fq '"reload-sing-box-runtime"' "$LIFECYCLE" ||
  fail "lifecycle publishes managed config before a guarded stop/start"
! grep -Fq '"reload-sing-box-runtime"' "$UPDATES" ||
  fail "subscription update publishes managed config before a guarded stop/start"
awk '
  /stop-managed-sing-box-runtime/ { stopped = NR }
  /commit-config-stage/ && stopped >= NR { bad = 1 }
  END { exit bad ? 1 : 0 }
' "$LIFECYCLE" || fail "normal/list transition does not stop before committing config"
grep -Fq '"stop-managed-sing-box-runtime", transition_timeout' "$UPDATES" ||
  fail "subscription update does not stop before rebuilding config"
grep -Fq '"stop-managed-sing-box-runtime", transition_timeout' "$LIFECYCLE" ||
  fail "DNS transition does not stop before patching config"

mkdir -p "$WORK/bin"
export TEST_PROCD_PID_FILE="$WORK/procd.pid"
export TEST_XRUST_PIDS_FILE="$WORK/xrust.pids"
export TEST_ACTION_LOG="$WORK/actions.log"
export TEST_LOG="$WORK/forkop.log"
export TEST_OLD_PID_FILE="$WORK/old.pid"
export TEST_STOP_MODE=""
export TEST_STOP_DELAY=0

cat >"$WORK/bin/ubus" <<'SH'
#!/bin/sh
if [ "${3:-}" = delete ]; then
  echo delete >>"$TEST_ACTION_LOG"
  exit 1
fi
pid="$(cat "$TEST_PROCD_PID_FILE" 2>/dev/null || true)"
case "$pid" in ''|*[!0-9]*) printf '{}\n' ;; *) printf '{"forkop-xrust":{"instances":{"main":{"running":true,"pid":%s}}}}\n' "$pid" ;; esac
SH
# Only substitute executable identity in the temporary copy. Keep real
# /proc enumeration, command lines and process start ticks.
cat >"$WORK/state.uc" <<'UC'
function fixture_readlink(path) {
    let pid = split(path, "/")[2];
    let ids = split(require("fs").readfile(getenv("TEST_XRUST_PIDS_FILE")) || "", chr(10));
    return index(ids, pid) >= 0 ? "/usr/bin/xrust" : null;
}
UC
sed '1{/^#!/d;}; s/fs\.readlink(/fixture_readlink(/g' "$STATE" >>"$WORK/state.uc"
STATE="$WORK/state.uc"
cat >"$WORK/bin/logger" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"$TEST_LOG"
exit 0
SH
cat >"$WORK/bin/xrust-init" <<'SH'
#!/bin/sh
set -eu
case "${1:-}" in
  stop)
    echo stop >>"$TEST_ACTION_LOG"
    old="$(cat "$TEST_OLD_PID_FILE")"
    case "${TEST_STOP_MODE:-}" in
      timeout) exit 0 ;;
      respawn)
        sleep 60 & replacement=$!
        printf '%s\n' "$replacement" >"$TEST_XRUST_PIDS_FILE"
        printf '%s\n' "$replacement" >"$TEST_PROCD_PID_FILE"
        kill "$old" 2>/dev/null || true
        exit 0
        ;;
      pid-mismatch)
        # Model a PID whose /proc identity no longer matches the captured
        # managed provenance. The helper must not start another instance.
        : >"$TEST_XRUST_PIDS_FILE"
        exit 0
        ;;
      delayed)
        (
          sleep "${TEST_STOP_DELAY:-1}"
          kill "$old" 2>/dev/null || true
          : >"$TEST_XRUST_PIDS_FILE"
          : >"$TEST_PROCD_PID_FILE"
        ) &
        exit 0
        ;;
      *)
        kill "$old" 2>/dev/null || true
        : >"$TEST_XRUST_PIDS_FILE"
        : >"$TEST_PROCD_PID_FILE"
        exit 0
        ;;
    esac
    ;;
  start)
    old="$(cat "$TEST_OLD_PID_FILE" 2>/dev/null || true)"
    if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
      echo start-before-old-exit >>"$TEST_ACTION_LOG"
      exit 1
    fi
    echo start >>"$TEST_ACTION_LOG"
    sleep 60 & replacement=$!
    printf '%s\n' "$replacement" >"$TEST_XRUST_PIDS_FILE"
    printf '%s\n' "$replacement" >"$TEST_PROCD_PID_FILE"
    exit 0
    ;;
  *) exit 1 ;;
esac
SH
chmod 0755 "$WORK/bin/ubus" "$WORK/bin/logger" "$WORK/bin/xrust-init"
: >"$TEST_PROCD_PID_FILE"
: >"$TEST_XRUST_PIDS_FILE"
: >"$TEST_ACTION_LOG"
: >"$TEST_LOG"

state() {
  PATH="$WORK/bin:$PATH" FORKOP_SING_BOX_INIT="$WORK/bin/xrust-init" \
    ucode -L "$LIB" "$STATE" "$@"
}
start_managed() {
  sleep 60 & managed_pid=$!
  printf '%s\n' "$managed_pid" >"$TEST_OLD_PID_FILE"
  printf '%s\n' "$managed_pid" >"$TEST_XRUST_PIDS_FILE"
  printf '%s\n' "$managed_pid" >"$TEST_PROCD_PID_FILE"
}
clear_processes() {
  for pid in "$managed_pid" "$extra_pid" "$new_pid"; do
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  done
  managed_pid=""; extra_pid=""; new_pid=""
  : >"$TEST_XRUST_PIDS_FILE"; : >"$TEST_PROCD_PID_FILE"; : >"$TEST_ACTION_LOG"; : >"$TEST_LOG"
}

# Repeating Stop on an absent service succeeds, but a failed procd delete
# must never signal a remaining runtime or report a completed Stop.
state stop-all-sing-box-runtime 0 || fail "absent runtime stop failed"
state stop-all-sing-box-runtime 0 || fail "repeated absent runtime stop failed"
[ ! -s "$TEST_ACTION_LOG" ] || fail "absent runtime attempted service deletion"
start_managed
if state stop-all-sing-box-runtime 0; then
  fail "failed service deletion with a live runtime was accepted"
fi
kill -0 "$managed_pid" || fail "failed service deletion signalled the runtime"
clear_processes

# An exited child may remain in procd briefly. Start must wait for that stale
# PID to disappear, without signalling it or entering the caller's retry path.
printf '%s\n' 424242 >"$TEST_PROCD_PID_FILE"
: >"$TEST_XRUST_PIDS_FILE"
( sleep 1; : >"$TEST_PROCD_PID_FILE" ) &
state start-managed-sing-box-runtime 4 ||
  fail "start rejected a stale procd PID that cleared within the timeout"
[ "$(grep -c '^start$' "$TEST_ACTION_LOG")" -eq 1 ] ||
  fail "stale procd PID caused repeated start attempts"
! grep -Fq '[fatal]' "$TEST_LOG" || fail "successful stale PID wait emitted a fatal transition log"
new_pid="$(cat "$TEST_PROCD_PID_FILE")"
kill -0 "$new_pid" 2>/dev/null || fail "runtime did not start after stale PID cleared"
clear_processes

# Cleanup/stop has the same convergence window. With no real Xrust it must
# wait for procd to clear and finish without calling stop or killing by PID.
printf '%s\n' 424243 >"$TEST_PROCD_PID_FILE"
: >"$TEST_XRUST_PIDS_FILE"
( sleep 1; : >"$TEST_PROCD_PID_FILE" ) &
state stop-managed-sing-box-runtime 4 ||
  fail "stop rejected a stale procd PID that cleared within the timeout"
[ ! -s "$TEST_ACTION_LOG" ] || fail "stale-only cleanup invoked the Xrust init script"
! grep -Fq '[fatal]' "$TEST_LOG" || fail "successful stale PID cleanup emitted a fatal transition log"
clear_processes

# A stale PID that does not converge remains fail-closed and logs the complete
# observed state. It must never reach init.d start.
printf '%s\n' 424244 >"$TEST_PROCD_PID_FILE"
: >"$TEST_XRUST_PIDS_FILE"
if state start-managed-sing-box-runtime 1; then
  fail "stale procd PID timeout unexpectedly succeeded"
fi
[ ! -s "$TEST_ACTION_LOG" ] || fail "stale PID timeout reached init.d start"
grep -Fq 'timed out waiting for stale procd PID to clear before start' "$TEST_LOG" ||
  fail "stale PID timeout did not emit a detailed fatal reason"
grep -Fq 'observed_procd_pid=424244, xrust_process_count=0' "$TEST_LOG" ||
  fail "stale PID timeout log omitted observed runtime state"
clear_processes

# Convergence is accepted only while there is no real sing-box. If one
# appears, fail immediately and leave it untouched.
printf '%s\n' 424245 >"$TEST_PROCD_PID_FILE"
: >"$TEST_XRUST_PIDS_FILE"
sleep 60 & extra_pid=$!
( sleep 1; printf '%s\n' "$extra_pid" >"$TEST_XRUST_PIDS_FILE" ) &
if state start-managed-sing-box-runtime 4; then
  fail "real Xrust appearing during stale PID wait was accepted"
fi
kill -0 "$extra_pid" 2>/dev/null || fail "stale PID guard killed an unexpected Xrust"
[ ! -s "$TEST_ACTION_LOG" ] || fail "unexpected Xrust reached init.d start"
grep -Fq 'Xrust process appeared while waiting for stale procd PID before start' "$TEST_LOG" ||
  fail "appearing Xrust did not emit a detailed fatal reason"
clear_processes

# A deliberately slow old process must be gone before init.d start is called.
start_managed
TEST_STOP_MODE=delayed TEST_STOP_DELAY=1 state controlled-replace-managed-sing-box-runtime 4 ||
  fail "slow managed replacement failed"
grep -qx 'stop' "$TEST_ACTION_LOG" || fail "slow replacement did not stop the old runtime"
grep -qx 'start' "$TEST_ACTION_LOG" || fail "slow replacement did not start the replacement"
! grep -q 'start-before-old-exit' "$TEST_ACTION_LOG" || fail "replacement started before exact old PID exit"
! kill -0 "$managed_pid" 2>/dev/null || fail "old managed PID remained after successful replacement"
new_pid="$(cat "$TEST_PROCD_PID_FILE")"
grep -qx "$new_pid" "$TEST_XRUST_PIDS_FILE" || fail "new runtime is not the sole managed process"
clear_processes

# A timeout must not launch a new runtime or kill the still-running old PID.
start_managed
if TEST_STOP_MODE=timeout state controlled-replace-managed-sing-box-runtime 1; then
  fail "old PID timeout unexpectedly succeeded"
fi
kill -0 "$managed_pid" 2>/dev/null || fail "timeout killed the old managed PID"
! grep -qx 'start' "$TEST_ACTION_LOG" || fail "timeout launched a replacement runtime"
clear_processes

# A changed PID identity (including PID reuse / starttime mismatch) is not an
# exit confirmation. It must fail closed before a replacement is launched.
start_managed
if TEST_STOP_MODE=pid-mismatch state controlled-replace-managed-sing-box-runtime 2; then
  fail "PID identity mismatch unexpectedly succeeded"
fi
kill -0 "$managed_pid" 2>/dev/null || fail "PID identity mismatch killed the original process"
! grep -qx 'start' "$TEST_ACTION_LOG" || fail "PID identity mismatch launched a replacement"
clear_processes

# A procd replacement during the bounded stop wait is unexpected: do not
# create another process on top of it.
start_managed
if TEST_STOP_MODE=respawn state controlled-replace-managed-sing-box-runtime 2; then
  fail "procd respawn race unexpectedly succeeded"
fi
! grep -qx 'start' "$TEST_ACTION_LOG" || fail "respawn race launched another runtime"
new_pid="$(cat "$TEST_PROCD_PID_FILE")"
kill -0 "$new_pid" 2>/dev/null || fail "fixture respawn did not remain observable"
clear_processes

# Ambiguous ownership is rejected before init.d stop; neither managed nor
# foreign process may be touched.
start_managed
sleep 60 & extra_pid=$!
printf '%s\n%s\n' "$managed_pid" "$extra_pid" >"$TEST_XRUST_PIDS_FILE"
if state controlled-replace-managed-sing-box-runtime 2; then
  fail "procd-owned plus foreign runtime unexpectedly transitioned"
fi
[ ! -s "$TEST_ACTION_LOG" ] || fail "ambiguous ownership reached init.d stop"
kill -0 "$managed_pid" 2>/dev/null || fail "ambiguous transition killed managed runtime"
kill -0 "$extra_pid" 2>/dev/null || fail "ambiguous transition killed foreign runtime"
clear_processes

# Foreign-only and two-foreign layouts are blocked before any service action.
sleep 60 & extra_pid=$!
printf '%s\n' "$extra_pid" >"$TEST_XRUST_PIDS_FILE"
if state controlled-replace-managed-sing-box-runtime 2; then
  fail "foreign-only runtime unexpectedly transitioned"
fi
[ ! -s "$TEST_ACTION_LOG" ] || fail "foreign-only layout reached init.d stop"
sleep 60 & new_pid=$!
printf '%s\n%s\n' "$extra_pid" "$new_pid" >"$TEST_XRUST_PIDS_FILE"
if state controlled-replace-managed-sing-box-runtime 2; then
  fail "two foreign runtimes unexpectedly transitioned"
fi
[ ! -s "$TEST_ACTION_LOG" ] || fail "two-foreign layout reached init.d stop"

printf '%s\n' 'controlled Xrust transition checks passed'
