#!/bin/sh
set -eu

# Use an installed Full instance on an explicitly selected VMware test VM.
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[ "${FORKOP_TEST_VM:-}" = 1 ] || fail 'set FORKOP_TEST_VM=1 on a test VM'
ubus call system board | grep -qi VMware || fail 'OpenWrt VMware VM required'
[ "$(cat /usr/share/forkop/edition 2>/dev/null || true)" != lite ] || fail 'Forkop X Full required'
CORE=/usr/bin/xrust
[ "${FORKOP_XRUST_BIN:-$CORE}" = "$CORE" ] || fail 'native Xrust path required'
version="$("$CORE" version)" || fail 'native Xrust is not installed'
printf '%s\n' "$version" | grep -Eq '^xrust version [0-9]+\.[0-9]+\.[0-9]+$' ||
  fail 'unexpected Xrust version banner'
printf '%s\n' "$version" | grep -q '^Edition: lite' && fail 'Xrust Full required'

if command -v unshare >/dev/null 2>&1; then
  set -- unshare
else
  set -- /bin/busybox unshare
fi
"$@" -m true 2>/dev/null || fail "mount namespace support required to test the deleted executable"

FORKOP_LIB="${FORKOP_LIB:-/usr/lib/forkop}"
STATE_UC="$FORKOP_LIB/service/state.uc"
WORK_DIR="$(mktemp -d /tmp/forkop-single-xrust.XXXXXX)"
DUPLICATE_PID=""
expected_pid=""
REAL_UBUS="$(command -v ubus)" || fail "ubus is not installed"

state() { ucode -L "$FORKOP_LIB" "$STATE_UC" "$@"; }
process_count() { state sing-box-process-count | tr -d '[:space:]'; }
table_policy_hash() {
  nft list table inet ForkopTable |
    sed -E 's/counter packets [0-9]+ bytes [0-9]+/counter packets X bytes Y/g' |
    sha256sum | awk '{print $1}'
}

is_test_process() {
  [ -n "$DUPLICATE_PID" ] && [ "$DUPLICATE_PID" != "$expected_pid" ] &&
    tr '\000' '\n' 2>/dev/null < "/proc/$DUPLICATE_PID/cmdline" |
      grep -Fxq -e "$WORK_DIR" -e "$WORK_DIR/duplicate.json"
}
stop_duplicate() {
  [ -n "$DUPLICATE_PID" ] || return 0
  if is_test_process; then kill "$DUPLICATE_PID" 2>/dev/null || true; fi
  wait "$DUPLICATE_PID" 2>/dev/null || true
  DUPLICATE_PID=""
}
cleanup() {
  stop_duplicate
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_duplicate() {
  for _ in 1 2 3 4 5; do
    if [ "$(readlink "/proc/$DUPLICATE_PID/exe" 2>/dev/null)" = "$CORE" ] &&
        is_test_process && [ "$(process_count)" = 2 ] &&
        netstat -lntp 2>/dev/null | awk -v owner="$DUPLICATE_PID/xrust" '
          $4 == "127.0.0.1:19081" && $NF == owner { found = 1 }
          END { exit !found }
        '; then
      return
    fi
    kill -0 "$DUPLICATE_PID" 2>/dev/null || fail "duplicate exited: $(cat "$WORK_DIR/duplicate.log")"
    sleep 1
  done
  fail "test-owned second Xrust runtime was not observed at $CORE"
}

reject_lifecycle() {
  [ "$(readlink "/proc/$DUPLICATE_PID/exe" 2>/dev/null)" = "$CORE" ] &&
    is_test_process && [ "$(process_count)" = "2" ] &&
    [ "$(state sing-box-service-runtime-pid)" = "$expected_pid" ] ||
    fail "duplicate or baseline PID disappeared before $*"
  if "$@" >/dev/null 2>&1; then
    fail "lifecycle accepted $* while Xrust ownership was ambiguous"
  fi
}

[ -r "$STATE_UC" ] || fail "Forkop state module is missing"
expected_pid="$(state sing-box-service-runtime-pid)" || fail "procd has no forkop-xrust PID"
[ "$(readlink "/proc/$expected_pid/exe")" = "$CORE" ] || fail "unexpected procd executable"
[ -n "$(nft list table inet ForkopTable 2>/dev/null)" ] || fail "healthy baseline has no ForkopTable"
table_hash="$(table_policy_hash)"
dhcp_hash="$(sha256sum /etc/config/dhcp | awk '{print $1}')"
installed_identity() {
  ucode -e 'let s = require("fs").stat(ARGV[0]); assert(s.dev != null && s.inode != null); print(s.dev.major, ":", s.dev.minor, ":", s.inode);' "$CORE"
}
core_identity="$(installed_identity)"
[ "$(process_count)" = "1" ] || fail "healthy baseline does not have exactly one Xrust runtime"
state sing-box-current-owned-service-runtime || fail "healthy PID is not the sole procd-owned Xrust"
state single-ready-sing-box-runtime || fail "healthy Xrust readiness failed"
state wait-forkop-stable-start forkop ForkopTable 0x04000000 0 2 ||
  fail "healthy Forkop state was not accepted"

cat >"$WORK_DIR/duplicate.json" <<'EOF'
{
  "log": { "level": "error" },
  "inbounds": [{ "type": "mixed", "tag": "duplicate-test", "listen": "127.0.0.1", "listen_port": 19081 }],
  "outbounds": [{ "type": "direct", "tag": "direct" }],
  "route": { "final": "direct" }
}
EOF

"$CORE" check -c "$WORK_DIR/duplicate.json" >/dev/null
XRUST_WORKERS=1 "$CORE" run -c "$WORK_DIR/duplicate.json" -D "$WORK_DIR" >"$WORK_DIR/duplicate.log" 2>&1 &
DUPLICATE_PID="$!"
wait_duplicate
[ "$(state sing-box-service-runtime-pid)" = "$expected_pid" ] ||
  fail "duplicate test changed the procd-owned Xrust PID"
if state single-ready-sing-box-runtime; then
  fail "duplicate Xrust process was accepted as ready"
fi
if state forkop-running forkop ForkopTable 0x04000000; then
  fail "duplicate Xrust process was accepted as running"
fi
if state wait-forkop-stable-start forkop ForkopTable 0x04000000 0 1; then
  fail "duplicate Xrust process was accepted as stable"
fi
reject_lifecycle /usr/bin/forkop reload on_config_change
reject_lifecycle /usr/bin/forkop restart
reject_lifecycle /usr/bin/forkop start
reject_lifecycle env FORKOP_INTERNAL_SERVICE_STOP=1 /usr/bin/forkop stop
reject_lifecycle env FORKOP_INTERNAL_SERVICE_STOP=1 /etc/init.d/forkop stop
[ "$(sha256sum /etc/config/dhcp | awk '{print $1}')" = "$dhcp_hash" ] ||
  fail "ambiguous stop changed the active DNS configuration"
/usr/bin/forkop get_ui_state >"$WORK_DIR/conflict-ui.json"
[ "$(jsonfilter -i "$WORK_DIR/conflict-ui.json" -e '@.service.forkop.restart_blocked')" = 1 ] ||
  fail "LuCI offered restart while Xrust ownership was ambiguous"
[ "$(jsonfilter -i "$WORK_DIR/conflict-ui.json" -e '@.service.forkop.stop_available')" = 1 ] ||
  fail "LuCI hid the stop action while a conflicting runtime remained"
[ "$(table_policy_hash)" = "$table_hash" ] ||
  fail "ambiguous Xrust ownership tore down the active nft policy"
[ "$(state sing-box-service-runtime-pid)" = "$expected_pid" ] ||
  fail "duplicate rejection restarted the procd-owned Xrust"
stop_duplicate

# Give a copy of the binary the canonical name only in the probe mount
# namespace. Unlink the copy while running. The installed inode is untouched.
mkdir "$WORK_DIR/core"
cp -p "$CORE" "$WORK_DIR/core/xrust"
host_mount_namespace="$(readlink /proc/self/ns/mnt)"
XRUST_WORKERS=1 "$@" -m /bin/sh -eu -c '
  own_mount_namespace="$(readlink /proc/self/ns/mnt)"
  [ -n "$own_mount_namespace" ] && [ "$own_mount_namespace" != "$1" ] || exit 1
  mount --make-rprivate / 2>/dev/null || mount -o rprivate /
  mount -o bind "$2/core" /usr/bin
  exec /usr/bin/xrust run -c "$2/duplicate.json" -D "$2"
' sh "$host_mount_namespace" "$WORK_DIR" >"$WORK_DIR/duplicate.log" 2>&1 &
DUPLICATE_PID="$!"
wait_duplicate
[ "$(installed_identity)" = "$core_identity" ] || fail "installed Xrust inode changed"
rm "$WORK_DIR/core/xrust"
[ "$(readlink "/proc/$DUPLICATE_PID/exe")" = "$CORE (deleted)" ] ||
  fail "probe did not retain the canonical deleted executable identity"
[ "$(process_count)" = "2" ] || fail "deleted executable escaped duplicate detection"
if state sing-box-single-owned-service-runtime; then
  fail "deleted foreign executable was accepted as owned runtime"
fi

stop_duplicate
for _ in 1 2 3 4 5; do
  [ "$(process_count)" = "1" ] && break
  sleep 1
done
[ "$(process_count)" = "1" ] || fail "test-owned duplicate did not exit"
state wait-forkop-stable-start forkop ForkopTable 0x04000000 0 4 ||
  fail "Forkop did not recover its accepted state after duplicate exit"

# In the hand-off fixture, only the native service PID query is simulated.
# The stale PID is a live shell and must never be treated as an Xrust owner.
mkdir "$WORK_DIR/fake-bin"
cat >"$WORK_DIR/fake-bin/ubus" <<'EOF'
#!/bin/sh
if [ "${1:-}" = call ] && [ "${2:-}" = service ] && [ "${3:-}" = list ] &&
    [ "$(jsonfilter -s "${4:-}" -e '@.name' 2>/dev/null)" = forkop-xrust ]; then
  printf '{"forkop-xrust":{"instances":{"client":{"running":true,"pid":%s}}}}\n' "$FORKOP_TEST_STALE_PID"
  exit 0
fi
exec "$FORKOP_REAL_UBUS" "$@"
EOF
chmod 700 "$WORK_DIR/fake-bin/ubus"
export FORKOP_REAL_UBUS="$REAL_UBUS"
export FORKOP_TEST_STALE_PID="$$"

[ "$(PATH="$WORK_DIR/fake-bin:$PATH" state sing-box-service-runtime-pid)" = "$FORKOP_TEST_STALE_PID" ] ||
  fail "stale PID fixture did not intercept the native procd lookup"
PATH="$WORK_DIR/fake-bin:$PATH" state sing-box-process-conflict ||
  fail "stale procd PID was not classified as ambiguous ownership"
if PATH="$WORK_DIR/fake-bin:$PATH" /usr/bin/forkop reload on_config_change >/dev/null 2>&1; then
  fail "lifecycle accepted reload while procd reported a stale forkop-xrust PID"
fi
[ "$(table_policy_hash)" = "$table_hash" ] ||
  fail "stale procd PID changed the active nft policy"
[ "$(sha256sum /etc/config/dhcp | awk '{print $1}')" = "$dhcp_hash" ] ||
  fail "stale procd PID changed the active DNS configuration"
[ "$(process_count)" = "1" ] ||
  fail "stale procd PID disturbed the sole Xrust process"
state sing-box-current-owned-service-runtime ||
  fail "healthy ownership did not recover after stale procd PID test"
state wait-forkop-stable-start forkop ForkopTable 0x04000000 0 4 ||
  fail "Forkop did not remain stable after stale procd PID test"
[ "$(state sing-box-service-runtime-pid)" = "$expected_pid" ] || fail "service PID changed"
[ "$(installed_identity)" = "$core_identity" ] || fail "installed Xrust inode changed"

printf 'Xrust single-process lifecycle checks passed\n'
