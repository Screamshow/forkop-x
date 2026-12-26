#!/bin/sh
# Run with FORKOP_TEST_VM=1 on a dedicated OpenWrt VMware guest with Forkop X.
set -eu
# shellcheck source=tests/helpers/list_lifecycle_vm.sh
. "$(dirname "$0")/helpers/list_lifecycle_vm.sh"

list_fixture_begin
add_discord_fixture
uci commit forkop

stage 'cold start downloads Discord IPv4 and IPv6 lists'
start_forkop
assert_ready
test -s "$TMP_RULESET_FOLDER/voice-community-subnets-lists-ruleset.json"
grep -Fq '66.22.192.0/18' "$TMP_RULESET_FOLDER/voice-community-subnets-lists-ruleset.json"
grep -Fq '2606:4700::/32' "$TMP_RULESET_FOLDER/voice-community-subnets-lists-ruleset.json"
test -s "$FORKOP_PERSISTENT_LIST_CACHE_DIR/manifest.json"
assert_list_clean

# The binary Discord domain ruleset is fetched by the guarded recovery worker
# when its cache is cold. Wait for validation and application before going offline.
stage 'recover the binary Discord ruleset and verify unguarded DNS'
unguarded() { test ! -e "$FORKOP_RULESET_RUNTIME_CACHE_DIR/guard.json"; }
wait_for 35 unguarded || fail 'Discord binary ruleset did not recover'
test -s "$FORKOP_RULESET_CACHE_DIR/manifest.json" || fail 'Discord binary ruleset cache was not written'
wait_for 10 dns_fixture_ok || fail 'Xrust DNS did not return the local fixture record after guard recovery'

stage 'restart uses the committed lists with the source offline'
stop_forkop
touch "$work/offline"
: > "$work/requests"
start_forkop
assert_ready
unguarded || fail 'cached binary ruleset unavailable on offline restart'
test ! -s "$work/requests" || fail 'offline restart attempted to fetch a cached fixture'
assert_list_clean

stage 'no cached subnet data and source unavailable'
stop_forkop
clear_list_cache
printf 'sing_box_config\n' > "$runtime_state/start.failure"
if start_forkop; then fail 'startup succeeded without the required subnet lists'; fi
initd cancel-scheduled-start-retry
test ! -e "$runtime_state/watchdog.ready"
test ! -e "$runtime_state/start.failure" || fail 'retryable list failure retained a permanent startup error'
core_absent || fail 'Xrust survived failed cold start'
assert_list_clean

stage 'the same configuration recovers when the source returns'
rm -f "$work/offline"
start_forkop
assert_ready
assert_list_clean
wait_for 10 dns_fixture_ok || fail 'Xrust DNS did not recover'
echo 'PASS: Discord cold start, cached offline restart and source recovery'
