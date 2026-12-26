#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
STATE="$ROOT/forkop/files/usr/lib/service/state.uc"
INITD="$ROOT/forkop/files/usr/lib/service/initd.uc"
LIFECYCLE="$ROOT/forkop/files/usr/lib/service/lifecycle.uc"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
cat >"$WORK/ubus" <<'SH'
#!/bin/sh
[ "$1 $2 $3" = "call service list" ] || exit 1
[ "$(printf %s "$4" | tr -d ' ')" = '{"name":"forkop-xrust"}' ] || exit 1
printf '{"forkop-xrust":{"instances":{"main":{"running":true,"pid":%s}}}}\n' "${FORKOP_TEST_SERVICE_PID:-0}"
SH
cat >"$WORK/sleep" <<'SH'
#!/bin/sh
exit 0
SH
chmod 0755 "$WORK/ubus" "$WORK/sleep"

# state.uc reads /proc via native fs, not a readlink subprocess. Redirect only
# those reads in the two test copies, retaining the actual exe, cmdline, PID
# and stat parsers. No process on the host belongs to this fixture.
mkdir "$WORK/proc"
export FORKOP_TEST_ROOT="$WORK" FORKOP_XRUST_BIN="$WORK/xrust"
: > "$FORKOP_XRUST_BIN"
cat >"$WORK/fixture_fs.uc" <<'UC'
let real = require("fs"), root = getenv("FORKOP_TEST_ROOT");
function local_path(path) {
    if (index(path, "/proc/") == 0)
        return root + path;
    assert(index(path, root + "/") == 0, "unexpected file access");
    return path;
}
return {
    readlink: path => real.readlink(local_path(path)),
    readfile: path => real.readfile(local_path(path)),
    glob: pattern => map(real.glob(local_path(pattern)) || [], path => substr(path, length(root))),
    rename: (a, b) => real.rename(local_path(a), local_path(b)),
    writefile: (path, value) => real.writefile(local_path(path), value),
    unlink: path => real.unlink(local_path(path))
};
UC
sed 's/require("fs")/require("fixture_fs")/;s/require("core.process_identity")/require("fixture_identity")/' \
    "$STATE" > "$WORK/state.uc"
sed 's/require("fs")/require("fixture_fs")/' \
    "$ROOT/forkop/files/usr/lib/core/process_identity.uc" > "$WORK/fixture_identity.uc"

marker="$WORK/upgrade.marker"
create_process() {
  mkdir "$WORK/proc/$1"
  ln -s "$FORKOP_XRUST_BIN" "$WORK/proc/$1/exe"
  printf '%s\000%s\000' "$FORKOP_XRUST_BIN" "$2" > "$WORK/proc/$1/cmdline"
  printf '%s (xrust) S 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 %s\n' "$1" "$3" > "$WORK/proc/$1/stat"
}
start_managed() { managed_pid=4101; create_process "$managed_pid" run 901; }
start_foreign() { foreign_pid=4102; create_process "$foreign_pid" run 902; }
start_foreign2() { foreign2_pid=4103; create_process "$foreign2_pid" run 903; }
state() { PATH="$WORK:$PATH" FORKOP_TEST_SERVICE_PID="${managed_pid:-0}" ucode -L "$WORK" -L "$ROOT/forkop/files/usr/lib" "$WORK/state.uc" "$@"; }

# The same executable running a non-proxy command is not another instance.
create_process 4104 check 904

# Exact managed PID/starttime is captured atomically, then a bounded wait
# succeeds only after that same process has exited.
start_managed
state write-managed-upgrade-sing-box-marker "$marker" || fail "managed provenance was not captured"
grep -qx 'format=1' "$marker" || fail "marker format missing"
grep -qx "pid=$managed_pid" "$marker" || fail "marker PID mismatch"
grep -qx 'start_ticks=901' "$marker" || fail "marker start time mismatch"
rm -rf "$WORK/proc/$managed_pid"
state wait-managed-upgrade-sing-box-exit "$marker" 1 120 || fail "exited managed PID did not recover"
[ ! -e "$marker" ] || fail "successful marker was not consumed"

# PID/starttime provenance never authorizes an extra foreign process: capture
# itself is refused while ownership is ambiguous.
start_managed
start_foreign
if state write-managed-upgrade-sing-box-marker "$marker"; then
  fail "procd+foreign sing-box unexpectedly received provenance"
fi
[ ! -e "$marker" ] || fail "ambiguous capture left a marker"
rm -rf "$WORK/proc/$managed_pid" "$WORK/proc/$foreign_pid"
unset managed_pid foreign_pid

# Foreign-only and two-foreign layouts remain conflicts. The lifecycle's
# guarded start/restart paths consume this predicate before they can stop
# anything, which is the safety contract for delayed retry.
start_foreign
if ! state sing-box-process-conflict; then
  fail "foreign-only sing-box was not blocked"
fi
start_foreign2
if ! state sing-box-process-conflict; then
  fail "two foreign sing-box processes were not blocked"
fi
rm -rf "$WORK/proc/$foreign_pid" "$WORK/proc/$foreign2_pid"
unset foreign_pid foreign2_pid

# A marker that points at a live PID with mismatched starttime is rejected and
# consumed, modelling PID reuse without authorizing the replacement process.
start_managed
state write-managed-upgrade-sing-box-marker "$marker" || fail "marker setup failed"
sed 's/^start_ticks=.*/start_ticks=1/' "$marker" >"$marker.new"
mv "$marker.new" "$marker"
if state wait-managed-upgrade-sing-box-exit "$marker" 1 120; then
  fail "reused/mismatched PID marker was accepted"
fi
[ ! -e "$marker" ] || fail "rejected marker was not consumed"
rm -rf "$WORK/proc/$managed_pid"
unset managed_pid

# Delayed retry is a guarded start, never a destructive restart.
[ "$(ucode -L "$ROOT/forkop/files/usr/lib" "$INITD" retry-start-on-wan-up-action 0 1 1)" = start ] ||
  fail "retry action is not guarded start"
grep -Fq '[ SERVICE_INIT, "start", "triggered" ]' "$INITD" || fail "retry does not use start"
grep -Fq '[ SERVICE_INIT, "restart", "triggered" ]' "$INITD" && fail "retry still uses restart"
grep -Fq 'sing-box-process-conflict' "$LIFECYCLE" || fail "lifecycle ownership guard missing"
grep -Fq 'wait-managed-upgrade-sing-box-exit' "$LIFECYCLE" || fail "managed wait is not before lifecycle guard"
grep -Fq '"forkop-stably-running"' "$LIFECYCLE" ||
  fail "duplicate start does not adopt a stable Forkop runtime"
grep -Fq 'treating duplicate start as successful' "$LIFECYCLE" ||
  fail "duplicate stable start is not explicitly idempotent"

# The duplicate-start fast path is deliberately narrower than merely finding
# a sing-box PID: it must use the full stable runtime predicate. This keeps a
# partial post-failure state on the guarded cold-start/retry path and continues
# to reject a foreign or ambiguous process layout.
stable_check_line="$(grep -nF '"forkop-stably-running"' "$LIFECYCLE" | head -n1 | cut -d: -f1)"
start_impl_line="$(grep -nF 'let status = start_impl();' "$LIFECYCLE" | head -n1 | cut -d: -f1)"
[ -n "$stable_check_line" ] && [ -n "$start_impl_line" ] && [ "$stable_check_line" -lt "$start_impl_line" ] ||
  fail "duplicate start must be accepted before cold-start sing-box creation"

printf 'startup ownership checks passed\n'
