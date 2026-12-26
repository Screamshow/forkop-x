#!/bin/sh
set -eu

# These probes intentionally share the VM's native process identity checks.
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ "${FORKOP_TEST_VM:-}" = 1 ] || fail 'set FORKOP_TEST_VM=1 on a test VM'
ubus call system board | grep -qi VMware || fail 'OpenWrt VMware VM required'
[ "$(cat /usr/share/forkop/edition 2>/dev/null || true)" != lite ] || fail 'Forkop X Full required'
core=/usr/bin/xrust
[ "${FORKOP_XRUST_BIN:-$core}" = "$core" ] || fail 'native Xrust path required'
version="$("$core" version)" || fail 'native Xrust is not installed'
printf '%s\n' "$version" | grep -Eq '^xrust version [0-9]+\.[0-9]+\.[0-9]+$' ||
    fail 'unexpected Xrust version banner'
printf '%s\n' "$version" | grep -q '^Edition: lite' && fail 'Xrust Full required'

lib="${FORKOP_LIB:-/usr/lib/forkop}"
work="$(mktemp -d /tmp/forkop-transient-xrust.XXXXXX)"
child=""
settler=""
expected=""

state() { ucode -L "$lib" "$lib/service/state.uc" "$@"; }
pid_is_probe() {
    [ -n "$child" ] && [ "$child" != "$expected" ] &&
        [ "$(readlink "/proc/$child/exe" 2>/dev/null)" = "$core" ] &&
        tr '\000' '\n' 2>/dev/null < "/proc/$child/cmdline" |
            grep -Fxq -e "$work/config.json" -e "$work/check.json"
}
stop_probe() {
    [ -n "$child" ] || return 0
    if pid_is_probe; then kill "$child" 2>/dev/null || true; fi
    wait "$child" 2>/dev/null || true
    child=""
}
cleanup() {
    [ -z "$settler" ] || wait "$settler" 2>/dev/null || true
    stop_probe
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_probe() {
    for _ in 1 2 3 4 5; do
        if pid_is_probe; then return; fi
        kill -0 "$child" 2>/dev/null || fail "probe exited: $(cat "$work/probe.log")"
        sleep 1
    done
    fail 'probe did not start'
}

expected="$(state sing-box-service-runtime-pid)" || fail 'forkop-xrust has no procd PID'
[ "$(readlink "/proc/$expected/exe")" = "$core" ] || fail 'unexpected procd executable'
state sing-box-current-owned-service-runtime || fail 'baseline is not owned'
state single-ready-sing-box-runtime || fail 'baseline is not ready'
cat > "$work/config.json" <<'EOF'
{
  "log": { "level": "error" },
  "inbounds": [],
  "outbounds": [{ "type": "direct", "tag": "direct" }],
  "route": { "final": "direct" }
}
EOF
"$core" check -c "$work/config.json" || fail 'invalid probe config'

# Block a real CLI check without adding a listener. Watch the real PID so
# the process-count assertion cannot pass just because the CLI already exited.
mkfifo "$work/check.json"
"$core" check -c "$work/check.json" > "$work/probe.log" 2>&1 &
child=$!
wait_probe
[ "$(state sing-box-process-count)" = 1 ] || fail 'CLI check was counted as a runtime'
if state sing-box-process-conflict; then fail 'CLI check blocked ownership'; fi
pid_is_probe || fail 'CLI check exited before the ownership observation'
stop_probe

start_probe() {
    # Native second runtime with no inbounds, DNS or external destinations.
    XRUST_WORKERS=1 "$core" run -c "$work/config.json" -D "$work" > "$work/probe.log" 2>&1 &
    child=$!
    wait_probe
    [ "$(state sing-box-process-count)" = 2 ] || fail 'second runtime was not observed'
}
start_transient() {
    start_probe
    ( sleep 2; if pid_is_probe; then kill "$child"; fi ) &
    settler=$!
}
wait_transient() {
    wait "$settler"
    settler=""
    wait "$child" 2>/dev/null || true
    child=""
}

start_transient
if state sing-box-process-conflict; then
    fail 'transient Xrust runtime caused a lasting ownership rejection'
fi
wait_transient

start_transient
ucode -L "$lib" "$lib/service/ui.uc" get-ui-state > "$work/ui.json"
wait_transient
[ "$(jsonfilter -i "$work/ui.json" -e '@.service.forkop.restart_blocked')" = 0 ] ||
    fail 'LuCI retained the transient restart block'
[ "$(jsonfilter -i "$work/ui.json" -e '@.service.forkop.running')" = 1 ] ||
    fail 'LuCI returned stale stopped state after ownership settled'

start_probe
state sing-box-process-conflict || fail 'persistent extra runtime was accepted'
stop_probe
[ "$(state sing-box-service-runtime-pid)" = "$expected" ] || fail 'service PID changed'
state sing-box-current-owned-service-runtime || fail 'baseline did not recover'
echo 'Xrust CLI, transient runtime and persistent ownership checks passed'
