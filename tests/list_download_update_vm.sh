#!/bin/sh
# Run with FORKOP_TEST_VM=1 on a dedicated OpenWrt VMware guest with Forkop X.
set -eu
# shellcheck source=tests/helpers/list_lifecycle_vm.sh
. "$(dirname "$0")/helpers/list_lifecycle_vm.sh"

list_fixture_begin
select_lists_proxy
add_plain_lists
uci commit forkop

stage 'selected connection downloads domain and subnet lists at startup'
start_forkop
assert_ready
domains="$TMP_RULESET_FOLDER/voice-remote-domains-ruleset.json"
subnets="$TMP_RULESET_FOLDER/voice-remote-subnets-ruleset.json"
manifest="$FORKOP_PERSISTENT_LIST_CACHE_DIR/manifest.json"
grep -Fq 'domain.fixture' "$domains"
grep -Fq '203.0.113.0/24' "$subnets"
grep -Fxq 'domains.lst http://127.0.0.1:4534' "$work/requests"
test "$(uci get forkop.settings.download_lists_via_proxy)" = 1
assert_list_clean

stage 'a running core handles unchanged list updates without replacing its PID'
runtime_pid=$(state sing-box-service-runtime-pid)
: > "$work/requests"
updates list-update
assert_ready
grep -Fxq 'domains.lst http://127.0.0.1:4534' "$work/requests"
test "$runtime_pid" = "$(state sing-box-service-runtime-pid)" || fail 'unchanged lists replaced the runtime'
assert_list_clean
cp "$manifest" "$work/manifest-good.json"
cp "$domains" "$work/domains-good.json"
cp "$subnets" "$work/subnets-good.json"

stage 'a failing source preserves the published generation and PID'
uci add_list forkop.voice.remote_domain_lists="$fixture_url/missing.lst"
uci commit forkop
if FORKOP_LIST_UPDATE_PREPARE_ONLY=1 updates list-update; then fail 'missing list source accepted'; fi
grep -Fxq 'missing.lst http://127.0.0.1:4534' "$work/requests"
cmp "$work/manifest-good.json" "$manifest"
cmp "$work/domains-good.json" "$domains"
cmp "$work/subnets-good.json" "$subnets"
test "$runtime_pid" = "$(state sing-box-service-runtime-pid)"
assert_list_clean
echo 'PASS: running list updates reuse Xrust and preserve valid data if a source fails'
