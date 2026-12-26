#!/bin/sh
# Run with FORKOP_TEST_VM=1 on a dedicated OpenWrt VMware guest with Forkop X.
set -eu
# shellcheck source=tests/helpers/list_lifecycle_vm.sh
. "$(dirname "$0")/helpers/list_lifecycle_vm.sh"

list_fixture_begin
select_lists_proxy
add_plain_lists
uci commit forkop

start_with_rejected_check() (
    export FORKOP_SINGBOX_CONFIG_FAIL_PHASE=check
    start_forkop
)

stage 'selected-section bootstrap starts without an existing core config'
test ! -e "$work/config.json"
start_forkop
assert_ready
grep -Fxq 'domains.lst http://127.0.0.1:4534' "$work/requests"
assert_list_clean
stop_forkop
/usr/bin/xrust check -c "$work/config.json"
cp "$work/config.json" "$work/config.valid"

stage 'a rejected bootstrap config preserves the previous core config'
clear_list_cache
: > "$work/requests"
if start_with_rejected_check; then fail 'bootstrap config check was bypassed'; fi
initd cancel-scheduled-start-retry
cmp "$work/config.valid" "$work/config.json"
test ! -s "$work/requests" || fail 'download began before bootstrap validation'
test ! -e "$runtime_state/watchdog.ready"
core_absent || fail 'Xrust survived bootstrap rejection'
assert_list_clean

stage 'final config rejection preserves the core config and validated list data'
# A direct list source avoids the bootstrap config check, so the injected
# rejection runs at the final validation after the list download completes.
uci set forkop.settings.download_lists_via_proxy=0
uci set forkop.settings.log_level=info
uci commit forkop
if start_with_rejected_check; then fail 'final config check was bypassed'; fi
initd cancel-scheduled-start-retry
cmp "$work/config.valid" "$work/config.json"
test -s "$FORKOP_PERSISTENT_LIST_CACHE_DIR/manifest.json"
grep -Fxq 'domains.lst direct' "$work/requests"
test ! -e "$runtime_state/watchdog.ready"
core_absent || fail 'Xrust survived final rejection'
assert_list_clean
echo 'PASS: Xrust bootstrap and final validation reject invalid candidates before publication'
