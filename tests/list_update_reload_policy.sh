#!/usr/bin/env bash
set -eo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RELOAD_UC="$ROOT_DIR/forkop/files/usr/lib/service/reload.uc"
STATE_UC="$ROOT_DIR/forkop/files/usr/lib/service/state.uc"
LIFECYCLE_UC="$ROOT_DIR/forkop/files/usr/lib/service/lifecycle.uc"
UPDATES_UC="$ROOT_DIR/forkop/files/usr/lib/components/updates.uc"
FORKOP_LIB="${FORKOP_TEST_LIB:-$ROOT_DIR/forkop/files/usr/lib}"
WORK_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

cat >"$WORK_DIR/base.json" <<'JSON'
{"section":[{".name":"alpha","enabled":"1","action":"connection","ports":"80","excluded_source_ip_cidr":["192.0.2.1/32"],"source_network_interfaces":["br-lan"],"remote_domain_lists":["https://lists.test/a.lst"]},{".name":"beta","enabled":"1","action":"block","community_lists":["telegram"]}]}
JSON
cat >"$WORK_DIR/local.json" <<'JSON'
{"section":[{".name":"alpha","enabled":"1","action":"block","ports":"443","excluded_source_ip_cidr":["192.0.2.2/32"],"source_network_interfaces":["guest"],"remote_domain_lists":["https://lists.test/a.lst"]},{".name":"beta","enabled":"1","action":"block","community_lists":["telegram"]}]}
JSON
cat >"$WORK_DIR/source.json" <<'JSON'
{"section":[{".name":"alpha","enabled":"1","action":"connection","ports":"80","remote_domain_lists":["https://lists.test/b.lst"]},{".name":"beta","enabled":"1","action":"block","community_lists":["telegram"]}]}
JSON
cat >"$WORK_DIR/reordered.json" <<'JSON'
{"section":[{".name":"beta","enabled":"1","action":"block","community_lists":["telegram"]},{".name":"alpha","enabled":"1","action":"connection","ports":"80","excluded_source_ip_cidr":["192.0.2.1/32"],"source_network_interfaces":["br-lan"],"remote_domain_lists":["https://lists.test/a.lst"]}]}
JSON

list_signature() {
  ucode -L "$FORKOP_LIB" "$STATE_UC" list-update-signature-fixture "$1"
}

base_signature="$(list_signature "$WORK_DIR/base.json")"
[ "$base_signature" = "$(list_signature "$WORK_DIR/local.json")" ] ||
  fail "local routing conditions changed the list source signature"
[ "$base_signature" = "$(list_signature "$WORK_DIR/reordered.json")" ] ||
  fail "section ordering changed the list source signature"
[ "$base_signature" != "$(list_signature "$WORK_DIR/source.json")" ] ||
  fail "a changed list URL did not change the list source signature"

write_section_fixture() {
  printf '{"section":[{".name":"probe","enabled":"1","action":"%s"%s}]}\n' "$2" "$3" >"$WORK_DIR/$1.json"
}

write_section_fixture empty connection ''
write_section_fixture community_domain connection ',"community_lists":["youtube"]'
write_section_fixture core_srs connection ',"rule_set":["https://lists.test/a.srs"]'
write_section_fixture remote_srs connection ',"remote_domain_lists":["https://lists.test/a.srs"]'
write_section_fixture remote_json connection ',"remote_domain_lists":["https://lists.test/a.json?version=1"]'
write_section_fixture text_domain connection ',"remote_domain_lists":["https://lists.test/a.lst"]'
write_section_fixture text_subnet connection ',"remote_subnet_lists":["https://lists.test/net.lst"]'
write_section_fixture binary_subnet connection ',"remote_subnet_lists":["https://lists.test/net.srs"]'
write_section_fixture mixed connection ',"rule_set_with_subnets":["https://lists.test/mixed.srs"]'
write_section_fixture community_mixed connection ',"community_lists":["telegram"]'
write_section_fixture dns_only_community_mixed dns ',"community_lists":["telegram"]'
write_section_fixture dns_empty dns ''
write_section_fixture plain_mixed connection ',"domain_ip_lists":["/tmp/mixed.lst"]'
write_section_fixture dns_plain_mixed dns ',"domain_ip_lists":["/tmp/mixed.lst"]'
write_section_fixture port_only connection ',"ports":"443"'
write_section_fixture port_domain connection ',"ports":"443","remote_domain_lists":["https://lists.test/a.srs"]'
write_section_fixture source_ip connection ',"source_ip_cidr":["192.0.2.0/24","2001:db8::/32"]'
write_section_fixture source_domain connection ',"source_ip_cidr":["192.0.2.0/24","2001:db8::/32"],"remote_domain_lists":["https://lists.test/a.srs"]'

expect_changes() {
  local before="$1" after="$2" expected="$3" actual='' kind
  for kind in list-update nft sing-box; do
    old="$(ucode -L "$FORKOP_LIB" "$STATE_UC" "$kind-signature-fixture" "$WORK_DIR/$before.json")"
    new="$(ucode -L "$FORKOP_LIB" "$STATE_UC" "$kind-signature-fixture" "$WORK_DIR/$after.json")"
    if [ "$old" = "$new" ]; then actual+="0"; else actual+="1"; fi
  done
  [ "$actual" = "$expected" ] || fail "$before -> $after expected list/nft/core $expected, got $actual"
}

for core_only in community_domain core_srs remote_srs remote_json; do
  expect_changes empty "$core_only" 001
  expect_changes "$core_only" empty 001
done
expect_changes empty text_domain 101
for projected in text_subnet binary_subnet mixed community_mixed plain_mixed; do
  expect_changes empty "$projected" 111
  expect_changes "$projected" empty 111
done
expect_changes dns_empty dns_only_community_mixed 001
expect_changes plain_mixed dns_plain_mixed 111
expect_changes port_only port_domain 011
expect_changes source_ip source_domain 011

printf 'format=1\nurltest_enabled_sections=old\n' >"$WORK_DIR/old.state"
printf 'format=1\n' >"$WORK_DIR/current.state"
plan_output="$(ucode "$RELOAD_UC" plan-state-files "$WORK_DIR/old.state" "$WORK_DIR/current.state" 0 0 0 0 0)"
printf '%s\n' "$plan_output" | grep -q 'urltest_new_enabled_sections' &&
  fail "obsolete URLTest plan field returned"
printf '%s\n' "$plan_output" | grep -qx "$(printf 'has_work\t0')" ||
  fail "old URLTest snapshot requested unnecessary reload"

plan_output="$(ucode "$RELOAD_UC" plan \
  svc dns sb nft list-old cron 1 sections \
  svc dns sb nft list-empty cron sections 0 \
  0 0 0 0 0)"
printf '%s\n' "$plan_output" | awk -F '\t' '$1 == "has_work" && $2 == "1" { found = 1 } END { exit found ? 0 : 1 }' ||
  fail "a removed last materialized list did not request work"

plan_output="$(ucode "$RELOAD_UC" plan \
  svc dns sb nft-old list cron 1 sections \
  svc dns sb nft-new list cron sections 0 \
  0 0 1 1 0)"
printf '%s\n' "$plan_output" | awk -F '\t' '$1 == "needs_nft_rebuild" && $2 == "1" { found = 1 } END { exit found ? 0 : 1 }' ||
  fail "local nft change did not request an nft rebuild"
printf '%s\n' "$plan_output" | awk -F '\t' '$1 == "needs_list_update" && $2 == "1" { found = 1 } END { exit found ? 0 : 1 }' ||
  fail "local nft change did not request restoration of downloaded subnet sets"

grep -Fq 'needs.nft_rebuild && context.has_nft_list_update_sources' "$RELOAD_UC" ||
  fail "an nft rebuild must refill downloaded subnet sets"

for local_key in '.action"' '.ports"' '.source_ip_cidr"' '.excluded_source_ip_cidr"' '.interfaces"'; do
  if awk -v needle="$local_key" '
    /function append_list_update_signature_body/ { active = 1 }
    active && index($0, needle) { found = 1 }
    active && /^}/ { exit found ? 0 : 1 }
    END { if (!active || !found) exit 1 }
  ' "$STATE_UC"; then
    fail "local condition $local_key leaked into the list source signature"
  fi
done

for source_key in community_lists remote_domain_lists remote_subnet_lists rule_set rule_set_with_subnets domain_ip_lists; do
  grep -Fq "$source_key:" "$STATE_UC" ||
    fail "list source signature does not track $source_key"
done

if awk '
  /function finish_list_update/ { active = 1 }
  active && /automatic-latency-test/ { found = 1 }
  active && /^}/ { exit found ? 0 : 1 }
  END { if (!active || !found) exit 1 }
' "$UPDATES_UC"; then
  fail "ordinary list updates must not schedule automatic latency tests"
fi

grep -Fq '[ "cp", "-R", "-p", TMP_RULESET_FOLDER + "/.", list_ruleset_snapshot_dir ]' "$UPDATES_UC" ||
  fail "list updates must preserve metadata for unchanged materialized rule sets"
[ "$(grep -Fc 'SERVICE_INIT, "reload", "list-content"' "$UPDATES_UC")" -eq 1 ] ||
  fail "changed list content must request exactly one final reload"
grep -Fq 'let reload_result = command_capture(command_from_args([ SERVICE_INIT, "reload", "list-content" ])' "$UPDATES_UC" &&
grep -Fq 'write_file(LIST_UPDATE_RELOAD_FILE, "apply-pending\n")' "$UPDATES_UC" &&
grep -Fq 'trim(reload_result.output) == "queued"' "$UPDATES_UC" ||
  fail "committed content must receive one final reload and retain a local retry on apply failure"
if grep -Fq '"consume-pending-reload"' "$UPDATES_UC"; then
  fail "only initd may claim a queued reload before applying list content"
fi
grep -Fq 'if (!applied)' "$UPDATES_UC" &&
  grep -Fq 'write_file(LIST_UPDATE_RELOAD_FILE, "1\n")' "$UPDATES_UC" ||
  fail "failed source transactions must preserve rather than execute a deferred reload"
grep -Fq 'module_status_with_env(UPDATES_UC, [ "prepare-list-change" ]' "$LIFECYCLE_UC" ||
  fail "source changes must prepare their composition in the owning reload"

grep -Fq 'if (plan.changed_list == 1)' "$LIFECYCLE_UC" ||
  fail "rule-set refresh must be guarded by a changed source signature"

if grep -Fq '"refresh-and-reload"' "$LIFECYCLE_UC" ||
   grep -Fq 'module_background(UPDATES_UC, [ "list-update" ])' "$LIFECYCLE_UC"; then
  fail "configuration edits must not launch a second source refresh/reload"
fi

grep -Fq 'if (refresh_manifest(proxy_address, false) != 0)' "$ROOT_DIR/forkop/files/usr/lib/xrust/ruleset_cache.uc" ||
  fail "unchanged rule-set content must not request a reload"
grep -Fq 'if (failed && (for_restart || !changed))' "$ROOT_DIR/forkop/files/usr/lib/xrust/ruleset_cache.uc" ||
  fail "a failed rule-set source must not suppress reload of other successful changes"

grep -Fq 'PERSISTENT_LIST_CACHE_DIR + "/last-success.timestamp"' "$UPDATES_UC" ||
  fail "successful list update time must survive a reboot"
grep -Fq 'finish_list_update(ok ? 0 : 1, ok, generation_changed)' "$UPDATES_UC" ||
  fail "a persistent cache failure must not roll back successfully applied runtime lists"
grep -Fq 'LIST_UPDATE_RUNTIME_STATE_FILE' "$UPDATES_UC" ||
  fail "a RAM-only successful update must suppress duplicate downloads during the same boot"
grep -Fq 'runtime-list-cache-active' "$LIFECYCLE_UC" ||
  fail "service reload must preserve a newer RAM-only list generation"
grep -Fq 'function prepare_list_downloads(sections, proxy_address, reuse_sources)' "$UPDATES_UC" ||
  fail "all remote list sources must pass preflight before active state changes"
grep -Fq 'FORKOP_NFT_BATCH_FILE: list_nft_candidate_file' "$UPDATES_UC" ||
  fail "list preparation must write to an isolated nft candidate"
grep -Fq 'discard_list_nft_candidate();' "$UPDATES_UC" ||
  fail "a finished list transaction must discard its unpublished nft candidate"
grep -Fq 'current_list_update_signature() != list_update_signature_at_start' "$UPDATES_UC" ||
  fail "a concurrent source edit must discard the stale downloaded generation"
grep -Fq 'module_background(UPDATES_UC, [ "list-update-after-start" ])' "$LIFECYCLE_UC" ||
  fail "startup must use cache-aware due scheduling instead of unconditional downloads"
if grep -Fq 'command_output_from_args([ "crontab", "-l" ])' "$UPDATES_UC"; then
  fail "cron refresh must not risk replacing user jobs after a failed BusyBox crontab read"
fi
grep -Fq 'fs.readfile(CRONTAB_FILE)' "$UPDATES_UC" ||
  fail "cron refresh must preserve user jobs by reading the backing file directly"

grep -Fq 'if (status == 0)' "$UPDATES_UC" ||
  fail "list_update_if_due scheduling contract is missing"
grep -Fq 'if (ok && subscription_outbounds_changed)' "$UPDATES_UC" ||
  fail "subscription updates must warm latency only after outbounds changed"
grep -Fq 'final_proxy_set_changed = proxy_signature_after != "" && proxy_signature_after != proxy_signature_before' "$UPDATES_UC" ||
  fail "subscription latency warm-up must use the final canonical proxy signature"
grep -Fq 'schedule_automatic_latency_test(proxy_signature_after)' "$UPDATES_UC" ||
  fail "changed proxy sets must persist pending latency work before launch"

printf 'list update/reload policy checks passed\n'
