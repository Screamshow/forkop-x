#!/bin/sh
# Run with FORKOP_TEST_VM=1 on a dedicated OpenWrt VMware guest with Forkop X.
set -eu
# shellcheck source=tests/helpers/list_lifecycle_vm.sh
. "$(dirname "$0")/helpers/list_lifecycle_vm.sh"

list_fixture_begin
select_lists_proxy
add_subscription_fixture
add_plain_lists
uci commit forkop

stage 'a fresh subscription supplies the selected connection for list bootstrap'
start_forkop
assert_ready
grep -Fq 'Fixture-A' "$work/config.json" || fail 'subscription outbound absent from Xrust config'
grep -Fxq 'subscription.txt direct' "$work/requests"
grep -Fxq 'domains.lst http://127.0.0.1:4534' "$work/requests"
grep -Fxq 'subnets.lst http://127.0.0.1:4534' "$work/requests"
grep -Fq 'domain.fixture' "$TMP_RULESET_FOLDER/voice-remote-domains-ruleset.json"
grep -Fq '203.0.113.0/24' "$TMP_RULESET_FOLDER/voice-remote-subnets-ruleset.json"
test "$(uci get forkop.settings.download_lists_via_proxy)" = 1
test "$(uci get forkop.settings.download_lists_via_proxy_section)" = voice
assert_list_clean
echo 'PASS: cold start fetched the subscription and materialized lists through its SOCKS outbound'
