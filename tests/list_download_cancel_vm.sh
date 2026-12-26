#!/bin/sh
# Run with FORKOP_TEST_VM=1 on a dedicated OpenWrt VMware guest with Forkop X.
set -eu
# shellcheck source=tests/helpers/list_lifecycle_vm.sh
. "$(dirname "$0")/helpers/list_lifecycle_vm.sh"

list_fixture_begin
select_lists_proxy
add_plain_lists
uci commit forkop
printf 'domains.lst\n' > "$work/hold"

stage 'cancel the list updater while its managed preparation runtime is live'
start_forkop > "$work/start.log" 2>&1 &
update_pid=$!
wait_for 30 test -s "$work/reached" || fail 'updater did not begin its fixture download'
test -s "$FORKOP_LIST_UPDATE_PID_FILE"
state sing-box-current-owned-service-runtime || fail 'managed preparation Xrust did not start'
test ! -e "$runtime_state/watchdog.ready"
updates stop-list-update
test ! -e "$FORKOP_LIST_UPDATE_PID_FILE" || fail 'cancellation did not clear the list updater identity'
startup_exited() { ! kill -0 "$update_pid" 2>/dev/null; }
wait_for 20 startup_exited || fail 'startup was still waiting for the held download after cancellation'
if wait "$update_pid"; then fail 'cancelled startup returned success'; fi
update_pid=
rm -f "$work/hold"
initd cancel-scheduled-start-retry
test ! -e "$runtime_state/watchdog.ready"
test ! -s "$FORKOP_PERSISTENT_LIST_CACHE_DIR/manifest.json"
core_absent || fail 'cancelled updater left its preparation Xrust running'
assert_list_clean
echo 'PASS: list cancellation stops the managed preparation runtime without publishing a generation'
