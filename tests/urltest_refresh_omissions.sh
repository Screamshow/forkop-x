#!/bin/sh
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FORKOP_LIB="$ROOT_DIR/forkop/files/usr/lib"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

export FORKOP_LIB
export FORKOP_VERSION=3.4.0
export TMP_SING_BOX_FOLDER="$WORK_DIR/xrust"
export TMP_XRUST_FOLDER="$TMP_SING_BOX_FOLDER"
export TMP_SUBSCRIPTION_FOLDER="$TMP_XRUST_FOLDER/subscriptions"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK_DIR/cache"
export FORKOP_RUNTIME_STATE_DIR="$WORK_DIR/state"
export FORKOP_SECTION_CACHE_DIR="$FORKOP_RUNTIME_STATE_DIR/section-cache"
export FORKOP_UCI_CONFIG_DIR="$WORK_DIR/config"
export FORKOP_UCI_SAVE_DIR="$WORK_DIR/uci-save"
export FORKOP_UCI_STATE_FILE="$WORK_DIR/uci.state"
export FORKOP_DNS_FAILOVER_STATE_FILE="$FORKOP_RUNTIME_STATE_DIR/dns-failover.json"
unset FORKOP_REFRESH_SELECTORS FORKOP_RECHECK_PRIORITY_CACHE
mkdir -p "$TMP_SUBSCRIPTION_FOLDER" "$FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR" \
    "$FORKOP_SECTION_CACHE_DIR" "$FORKOP_UCI_CONFIG_DIR" "$FORKOP_UCI_SAVE_DIR"
: >"$FORKOP_UCI_CONFIG_DIR/forkop"
: >"$FORKOP_UCI_STATE_FILE"

fixture="$WORK_DIR/fixture.json"
output="$WORK_DIR/generated.json"
snapshot="$WORK_DIR/selector-snapshot"
txn="$TMP_SUBSCRIPTION_FOLDER/.update-rollback"
source="$TMP_SUBSCRIPTION_FOLDER/main-subscription-1"
url='https://fixture.example/sub'
empty='main-urltest-choice-out'
working='main-urltest-working-out'
priority='main-priority-backup-out'
timestamp_key="$(FORKOP_TEST_FEED_URL="$url" ucode -L "$FORKOP_LIB" -e '
    print(require("xrust.rulesets").hash12(getenv("FORKOP_TEST_FEED_URL")));
')"

cat >"$fixture" <<'JSON'
{
  "settings": {".name":"settings",".type":"settings","log_level":"warn"},
  "section": [{
    ".name":"main",".type":"section","enabled":"1","action":"connection",
    "subscription_urls":["https://fixture.example/sub"]
  }],
  "urltest": [
    {".name":"choice",".type":"urltest","section":"main","name":"My_Choice",
     "filter_mode":"include","include_regex":["^Preferred$"]},
    {".name":"working",".type":"urltest","section":"main","name":"Working",
     "filter_mode":"include","include_regex":["^Healthy$"]}
  ],
  "priority_group": [
    {".name":"backup",".type":"priority_group","section":"main","name":"Backup"}
  ],
  "priority_level": [
    {".name":"standby",".type":"priority_level","group":"backup","name":"Standby",
     "order":"0","filter_mode":"include","include_regex":["^Spare$"]}
  ]
}
JSON

cat >"$WORK_DIR/before.raw" <<'JSON'
{"outbounds":[
  {"type":"vless","tag":"Preferred","server":"preferred.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
  {"type":"vless","tag":"Healthy","server":"healthy.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
  {"type":"vless","tag":"Spare","server":"spare.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"}
]}
JSON
sed '/"tag":"Preferred"/d;s/healthy\.example/updated.example/' "$WORK_DIR/before.raw" >"$WORK_DIR/after.raw"
normalize() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/parser.uc" normalize-content "$1" "$2"
    SOURCE_PATH="$2" SOURCE_URL="$url" ucode -L "$FORKOP_LIB" -e '
        let path = getenv("SOURCE_PATH");
        let payload = json(require("fs").readfile(path));
        assert(require("subscription.source_cache").publish(path, payload, {
            url: getenv("SOURCE_URL"), user_agent: "INCY/" + getenv("FORKOP_VERSION"), hwid: ""
        }));
    '
}
normalize "$WORK_DIR/before.raw" "$WORK_DIR/before.json"
normalize "$WORK_DIR/after.raw" "$WORK_DIR/after.json"
cp "$WORK_DIR/before.json" "$source.json"

generate() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/generator.uc" generate-config-fixture \
        "${1:-$fixture}" "$output" 127.0.0.1
}
reject() {
    rc=0
    generate "$@" 2>"$WORK_DIR/error" || rc=$?
    if [ "$rc" -ne 2 ] || ! grep -q "URLTest group 'My_Choice'.*no usable proxy" "$WORK_DIR/error"; then
        cat "$WORK_DIR/error" >&2
        printf 'Expected a controlled rejection of the empty URLTest group\n' >&2
        exit 1
    fi
}
finish() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" finish-source-update "$1"
}
publish() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" publish-section-cache "$output"
}
refresh() {
    mkdir -p "$txn"
    cp "$source.json" "$txn/main-subscription-1.json"
    cp "$1" "$source.json"
    date +%s >"$txn/main.$timestamp_key.timestamp"
}
choose() {
    printf '{"main-out":"%s"}\n' "$1" >"$snapshot"
}
live_groups() {
    printf '{"main-out":%s}\n' "$1" >"$snapshot.groups"
}
check_output() {
    ucode -e '
        let fs = require("fs");
        let cfg = json(fs.readfile(ARGV[0]));
        let cache = json(fs.readfile(ARGV[0] + ".section-cache/main.json"));
        let selected = ARGV[1], empty = ARGV[2], expected_host = ARGV[3];
        let live = {};
        for (let item in cfg.outbounds)
            live[item.tag] = item;
        if (expected_host != "") {
            assert(live["main-out"].default == selected, "selected group was not preserved");
            assert(index(live["main-out"].outbounds, empty) < 0, "dangling selector reference");
            assert(!live[empty], "empty URLTest remains in the Xrust configuration");
            assert(!cache.urltestGroups?.[empty], "empty URLTest remains in section metadata");
            assert(!cache.outboundMetadata.names[empty], "empty URLTest remains in outbound metadata");
            assert(live.Healthy?.server == expected_host, "updated proxy did not reach the core configuration");
            assert(index(live["main-out"].outbounds, "direct-out") < 0, "direct bypass added");
        }
        else {
            assert(live[empty]?.outbounds[0] == "Preferred", "restored group did not get its member");
            assert(cache.urltestGroups?.[empty], "restored group missing from section metadata");
            assert(index(live["main-out"].outbounds, empty) >= 0, "restored selector choice missing");
        }
    ' "$output" "$1" "$empty" "$2"
    if [ -n "${FORKOP_TEST_XRUST_BIN:-}" ]; then
        "$FORKOP_TEST_XRUST_BIN" check -c "$output"
    fi
}

# Seed the applied policy from the actual output of the working configuration.
generate
check_output "" ""
publish
live_groups "[\"$empty\",\"$working\",\"$priority\"]"
choose "$working"

cp "$WORK_DIR/after.json" "$source.json"
FORKOP_REFRESH_SELECTORS="$snapshot" reject
cp "$WORK_DIR/before.json" "$source.json"
refresh "$WORK_DIR/after.json"
for selected in "$empty" unknown Healthy direct-out; do
    choose "$selected"
    FORKOP_REFRESH_SELECTORS="$snapshot" reject
done
choose "$working"
live_groups "[\"$working\",\"$priority\"]"
FORKOP_REFRESH_SELECTORS="$snapshot" reject
live_groups "[\"$empty\",\"$working\",\"$priority\"]"
sed 's/Preferred/NeverMatched/' "$fixture" >"$WORK_DIR/edited.json"
FORKOP_REFRESH_SELECTORS="$snapshot" reject "$WORK_DIR/edited.json"
reject

choose "$priority"
FORKOP_REFRESH_SELECTORS="$snapshot" generate
check_output "$priority" updated.example
choose "$working"
FORKOP_REFRESH_SELECTORS="$snapshot" generate
check_output "$working" updated.example
finish rollback
cmp "$WORK_DIR/before.json" "$source.json"
generate
check_output "" ""

# Publish the accepted generation and rebuild without the live snapshot.
refresh "$WORK_DIR/after.json"
FORKOP_REFRESH_SELECTORS="$snapshot" generate
publish
finish commit
rm "$source.json"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" restore-persistent-source \
    main-subscription-1 "$TMP_SUBSCRIPTION_FOLDER" "$FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR" \
    "$url" "INCY/$FORKOP_VERSION" "" "INCY/$FORKOP_VERSION"
cmp "$source.json" "$WORK_DIR/after.json"
generate
check_output "$working" updated.example

# The next feed restores the candidate. A regular rebuild can use both groups.
live_groups "[\"$working\",\"$priority\"]"
refresh "$WORK_DIR/before.json"
FORKOP_REFRESH_SELECTORS="$snapshot" generate
check_output "" ""
publish
finish commit
generate
check_output "" ""

# URLTest-only: exercise the actual probe gate and selector capture with a
# synthetic Clash response. No Priority group can trigger the probe here.
ucode -e '
    let data = json(require("fs").readfile(ARGV[0]));
    delete data.priority_group;
    delete data.priority_level;
    print(sprintf("%J", data));
' "$fixture" >"$WORK_DIR/only.json"
fixture="$WORK_DIR/only.json"
generate
publish
refresh "$WORK_DIR/after.json"
FIXTURE="$fixture" ucode -L "$FORKOP_LIB" -e '
    let data = json(require("fs").readfile(getenv("FIXTURE")));
    require("config.connections").set_item_sections_from_data(data);
    assert(require("subscription.priority_omissions").needs_recheck(data.section),
        "unverified offline URLTest refresh would reach flash");
'
FORKOP_RECHECK_PRIORITY_CACHE=1 reject
snapshot="$WORK_DIR/stage.selectors"
{
    cat <<'UC'
let fs = require("fs"), common = require("core.common");
let LIB_DIR = "lib", CONFIG_NAME = "forkop";
let uci_core = { section_objects: (config, kind) => kind == "urltest" ? [ {}, {} ] : [] };
function clash_api_json(action) {
    return { proxies: { "main-out": { type: "Selector", now: "main-urltest-working-out",
        all: [ "Healthy", "main-urltest-choice-out", "main-urltest-working-out" ] } } };
}
function service_state_success(args) { return true; }
function subscription_cache_env() { return {}; }
function module_env_capture(env, args) {
    assert(fs.stat(env.FORKOP_REFRESH_SELECTORS), "URLTest-only probe missing");
    return { output: "", status: 0 };
}
UC
    sed -n '/^function \(as_string\|array_or_empty\|object_or_empty\|string_array_contains\|priority_selector\|selector_state_from_proxies_payload\|capture_selector_state\|save_selector_state\)(/,/^}/p' "$FORKOP_LIB/service/lifecycle.uc"
    echo 'function module_success(args) { return save_selector_state(args[2], args[3]) == 0; }'
    sed -n '/^function xrust_runtime_success(/,/^}/p' "$FORKOP_LIB/components/updates.uc"
    echo 'assert(xrust_runtime_success(["prepare-config-stage", "", "", "", "", ARGV[0]]));'
} >"$WORK_DIR/probe.uc"
ucode -L "$FORKOP_LIB" "$WORK_DIR/probe.uc" "$WORK_DIR/stage"
FORKOP_REFRESH_SELECTORS="$snapshot" generate
check_output "$working" updated.example
ucode -L "$FORKOP_LIB" -e '
    let policy = require("subscription.priority_omissions");
    assert(policy.matches({"main-out":"main-urltest-working-out"}));
    assert(!policy.matches({"main-out":"main-urltest-choice-out"}), "late selector change accepted");
'
finish rollback
printf 'Inactive URLTest refresh, active selection, rollback, cold rebuild and recovery passed\n'
