#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="$ROOT/forkop/files/usr/lib"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export FORKOP_LIB="$LIB" FORKOP_UCI_STATE_FILE="$WORK/uci"
export FORKOP_RULESET_CACHE_DIR="$WORK/flash" FORKOP_RULESET_RUNTIME_CACHE_DIR="$WORK/runtime"
export FORKOP_RULESET_RUNTIME_MANIFEST="$WORK/boot.json" FORKOP_RUNTIME_STATE_DIR="$WORK/state"
export FORKOP_PERSISTENT_LIST_CACHE_DIR="$WORK/lists" TMP_XRUST_FOLDER="$WORK/core"
export FORKOP_SING_BOX_CONFIG_PATH="$WORK/config.json"
export TMP_RULESET_FOLDER="$WORK/core/rulesets" FORKOP_PREPARED_LIST_NFT_FILE="$WORK/projected.nft"
export FORKOP_RULESET_GUARD_MAP=1 XRUST_WORKERS=1
mkdir -p "$WORK/bin" "$WORK/state" "$TMP_RULESET_FOLDER"
export PATH="$WORK/bin:$PATH"
printf '#!/bin/sh\nexit 22\n' >"$WORK/bin/curl"
chmod +x "$WORK/bin/curl"
cat >"$WORK/uci" <<'EOF'
forkop.settings=settings
forkop.protected=section
forkop.protected.enabled=1
forkop.protected.action=block
forkop.protected.rule_set_with_subnets=https://fixture.test/ip.srs
EOF
cat >"$WORK/fixture.json" <<'EOF'
{"settings":{"dns_server":"1.1.1.1","disable_quic_vpn":"1","disable_quic":"0"},
"section":[
{".name":"special",".type":"section","enabled":"1","action":"dns","dns_type":"udp","dns_server":"9.9.9.9","rule_set":["https://fixture.test/domains.json"],"source_ip_cidr":["192.168.10.0/24"],"excluded_source_ip_cidr":["192.168.10.2/32"]},
{".name":"allow",".type":"section","enabled":"1","action":"bypass","domain_suffix":["other.test"]},
{".name":"protected",".type":"section","enabled":"1","action":"connection","outbound_jsons":"{\"type\":\"direct\"}","resolve_real_ip_for_routing":"1","rule_set_with_subnets":["https://fixture.test/ip.srs"],"source_ip_cidr":["192.168.1.0/24"],"excluded_source_ip_cidr":["192.168.1.11/32"],"ports":["443","5000-5010"]},
{".name":"second",".type":"section","enabled":"1","action":"block","rule_set":["https://fixture.test/ip.srs"]}]}
EOF
ucode -L "$LIB" "$LIB/components/updates.uc" prepare-guarded-list-nft
test -f "$FORKOP_PREPARED_LIST_NFT_FILE"
test ! -e "$TMP_XRUST_FOLDER/list-generation/manifest.json"
ucode -L "$LIB" "$LIB/xrust/generator.uc" generate-config-fixture "$WORK/fixture.json" "$WORK/config.json" 127.0.0.1 0 1 '' 0.0.70
cp "$WORK/config.json" "$WORK/staged.json"
cache() { ucode -L "$LIB" "$LIB/xrust/ruleset_cache.uc" "$@"; }
FORKOP_RULESET_PROJECTION_PENDING=1 cache materialize-config "$WORK/config.json" cache-only
ucode -e '
let fs = require("fs"), cfg = json(fs.readfile(ARGV[0])), guard = json(fs.readfile(ARGV[1]));
assert(guard.projection && guard.sections.protected && guard.sections.second && !guard.sections.special);
assert(!length(cfg.route.rule_set) && index(sprintf("%J",cfg), "_forkop_") < 0);
let found = false;
for (let rule in cfg.route.rules) {
    let m = rule.rules?.[0];
    if (m?.source_ip_cidr?.[0] == "192.168.1.0/24") {
        assert(rule.action == "reject" && !rule.outbound && !m.rule_set && m.port[0] == 443);
        assert(m.port_range[0] == "5000:5010" && rule.rules[1].invert);
        found = true;
    }
}
assert(found, "missing scoped reject");
assert(length(filter(cfg.dns.rules, r => r.action == "reject" && r.rules?.[1]?.invert)) == 1, "DNS scope lost");
' "$WORK/config.json" "$WORK/runtime/guard.json"
if [ -n "${FORKOP_XRUST_BIN:-}" ]; then
    "$FORKOP_XRUST_BIN" check -c "$WORK/config.json"
fi
cp "$WORK/runtime/guard.json" "$WORK/before"
cp "$WORK/staged.json" "$WORK/retry.json"
FORKOP_RULESET_COLD_START=1 cache materialize-config "$WORK/retry.json" cache-only
test -s "$WORK/runtime/guard.json.candidate"
cmp "$WORK/runtime/guard.json" "$WORK/before"
printf '{"route":{"rules":[]}}' >"$WORK/retry.json"
FORKOP_RULESET_COLD_START=1 cache materialize-config "$WORK/retry.json" cache-only
test ! -e "$WORK/runtime/guard.json.candidate"
cmp "$WORK/runtime/guard.json" "$WORK/before"
if cache materialize-config "$WORK/staged.json" required stage; then exit 1; fi
cmp "$WORK/runtime/guard.json" "$WORK/before"
echo 'Scoped SRS routing, DNS, projection fallback and rejected reload passed'

# Run the entire lifecycle start_main with isolated module doubles. A cold
# retry cannot transfer ownership until the complete nft batch succeeds.
{
cat <<'UC'
let fs = require("fs"), RULESET_GUARD = ARGV[0] + "/owner", COLD_LIST_NFT = ARGV[0] + "/fragment";
let NFT_UC, SUBSCRIPTION_CACHE_UC, STATE_UC, UPDATES_UC, SINGBOX_UC, PRIORITY_UC;
let permanent_start_failure, startup_config_fingerprint, subscription_deferred_sections;
let runtime_constants = { PROVIDER_DNS_UNAVAILABLE: 15 }, projection_pending, cold_ruleset_guard = "";
let trace, scenario;
function validate_start_config() { return 0; }
function log_message() {}
function external_config_fingerprint() {}
function acquire_start_subscription_update_lock() { return true; }
function release_start_subscription_update_lock() {}
function guard_cold_lists() { push(trace, "guard"); return 0; }
function prepare_subscription_caches() { assert(trace[0] == "guard"); return 0; }
function clear_start_failure() {}
function start_phase_failed(phase, rc) { return rc; }
function module_success(m, args) {
    if (args[0] == "has-list-update-sources" || args[0] == "has-nft-list-update-sources")
        return scenario != "standalone";
    return args[0] != "restore-list-cache" || scenario == "healthy";
}
function command_env() { return ""; }
function module_command(m, args) { assert(args[0] == "prepare-cached-list-nft"); return "prepare"; }
function command_capture(cmd) { assert(trim(cmd) == "prepare"); return { status: 0 }; }
function prepare_lists_for_cold_start() {
    if (scenario == "plain-failure")
        return 1;
    projection_pending = true;
    return 0;
}
function module_status(m, args) {
    if (args[0] == "apply-prepared-list-nft") push(trace, "fragment");
    return 0;
}
function remove_file() {}
function singbox_init_config(prepared) {
    assert(!!prepared == (scenario != "standalone"));
    assert(projection_pending == (scenario != "healthy" && scenario != "standalone"));
    if (scenario != "healthy") fs.writefile(RULESET_GUARD + ".candidate", "next");
    return 0;
}
function nft_candidate_begin() { push(trace, "begin"); return true; }
function nft_rebuild_runtime() {
    assert(cold_ruleset_guard == (scenario == "healthy" ? "" : RULESET_GUARD + ".candidate"));
    push(trace, "base"); return 0;
}
function nft_populate_runtime_sets() {
    assert(!!cold_ruleset_guard == (scenario != "healthy"));
    push(trace, "sets"); return 0;
}
function nft_candidate_finish(commit) {
    assert(commit && fs.readfile(RULESET_GUARD) == "previous");
    push(trace, "commit"); return scenario != "fail";
}
function refresh_cron() { return 0; }
function start_sing_box_and_wait() { push(trace, "start"); return 0; }
UC
sed -n '/^function start_main(/,/^}/p' "$LIB/service/lifecycle.uc"
cat <<'UC'
for (scenario in ["fail", "guard", "healthy", "standalone", "plain-failure"]) {
    trace = [];
    projection_pending = false;
    fs.writefile(RULESET_GUARD, "previous");
    assert(start_main() == (scenario == "fail" || scenario == "plain-failure" ? 1 : 0));
    if (scenario == "plain-failure") {
        assert(join(",", trace) == "guard" && fs.readfile(RULESET_GUARD) == "previous");
        continue;
    }
    let fragment = scenario == "standalone" ? "" : ",fragment";
    assert(join(",", trace) == "guard,begin,base" + fragment + ",sets,commit" + (scenario == "fail" ? "" : ",start"));
    assert(fs.readfile(RULESET_GUARD) == (scenario == "fail" ? "previous" : scenario == "healthy" ? null : "next"));
}
UC
} >"$WORK/cold.uc"
ucode "$WORK/cold.uc" "$WORK"
echo 'Cold nft publication and previous guard retention passed'

# Keep two acknowledged generations and prove that neither an uncommitted
# file nor a new URL inherits trust from a file in the same directory.
if [ -z "${FORKOP_XRUST_BIN:-}" ]; then exit 0; fi
export PAYLOAD="$WORK/source"
cat >"$WORK/bin/curl" <<'EOF'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in --output) cp "$PAYLOAD" "$2"; exit $?;; *) shift;; esac
done
exit 1
EOF
printf '{"route":{"rule_set":[{"type":"remote","url":"https://fixture.test/domain.json","tag":"match","format":"source"}],"rules":[{"rule_set":"match","outbound":"via"}]}}' >"$WORK/remote"
materialize() {
    cp "$WORK/remote" "$WORK/config.json"
    cache materialize-config "$WORK/config.json" "$1"
}
active_path() { ucode -e 'print(json(require("fs").readfile(ARGV[0])).route.rule_set[0].path)' "$WORK/config.json"; }
printf '{"version":1,"rules":[{"domain_suffix":["one.test"]}]}' >"$PAYLOAD"
materialize required
first=$(active_path)
cache prune-applied
printf '{"version":1,"rules":[{"domain_suffix":["two.test"]}]}' >"$PAYLOAD"
cache refresh
materialize required
second=$(active_path)
[ "$first" != "$second" ]
cache prune-applied
test -s "$first"
printf 'broken' >"$WORK/flash/manifest.json"
materialize cache-only
[ "$(active_path)" = "$second" ]
cp "$first" "$second"
materialize cache-only
[ "$(active_path)" = "$first" ]
sed 's@fixture.test@different.test@g' "$WORK/remote" >"$WORK/config.json"
cache materialize-config "$WORK/config.json" cache-only
grep -q reject "$WORK/config.json"
test -f "$WORK/runtime/guard.json"
echo 'ACK history, damaged index, parseable substitution and URL isolation passed'

# A valid, independent projected source can restore the cache offline.
export FORKOP_RUNTIME_LIST_GENERATION_DIR="$WORK/projected"
mkdir -p "$WORK/projected"
cp "$PAYLOAD" "$WORK/projected/source-1"
printf '{"files":[{"kind":"source","source_format":"json","name":"source-1","url":"https://fixture.test/domain.json","size":%s,"md5":"%s"}]}' \
    "$(wc -c <"$PAYLOAD")" "$(md5sum "$PAYLOAD" | cut -d' ' -f1)" >"$WORK/projected/manifest.json"
printf 'broken' >"$first"
FORKOP_LIST_MATERIALIZATION_PREPARED=1 materialize cache-only
cmp "$PAYLOAD" "$(active_path)"
cmp "$PAYLOAD" "$WORK/projected/source-1"
test ! -e "$WORK/runtime/guard.json"
echo 'Offline projection recovery preserved the original source'

# Refuse a required operation without any usable generation. A cold start
# must still be able to publish guards and retry when flash is unwritable.
export FORKOP_RULESET_CACHE_DIR="$WORK/not-a-dir"
printf 'busy' >"$FORKOP_RULESET_CACHE_DIR"
export FORKOP_RULESET_RUNTIME_CACHE_DIR="$WORK/low-ram"
export FORKOP_RULESET_RUNTIME_MANIFEST="$WORK/low-ram/boot.json"
export FORKOP_LIST_DOWNLOAD_MIN_FREE_BYTES=9000000000000
if materialize cache-required; then exit 1; fi
cmp "$WORK/remote" "$WORK/config.json"
materialize cache-only
grep -q reject "$WORK/config.json"
if cache refresh-if-due; then exit 1; fi
test -s "$WORK/low-ram/guard.json"
unset FORKOP_LIST_DOWNLOAD_MIN_FREE_BYTES
cache refresh-if-due
materialize cache-only
cmp "$PAYLOAD" "$(active_path)"
test ! -e "$WORK/low-ram/guard.json"
grep -qx busy "$WORK/not-a-dir"
echo 'Flash failure and download reserve preserved the guard until recovery'
