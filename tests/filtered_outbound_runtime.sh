#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORKOP_LIB="$ROOT_DIR/forkop/files/usr/lib"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# Only selected nodes, plus their complete dependency graph, may be removed
# from consideration for pruning. External references must remain valid.
ucode -L "$FORKOP_LIB" -e '
let reachability = require("xrust.outbound_reachability");
let config = {
    outbounds: [
        {tag:"section",type:"selector",outbounds:["chosen","group"]},
        {tag:"group",type:"urltest",outbounds:["chosen"]},
        {tag:"chosen",type:"vless",detour:"chain"},
        {tag:"chain",type:"socks",detour:"cycle"},
        {tag:"cycle",type:"socks",detour:"chain"},
        {tag:"unused-group",type:"urltest",outbounds:["unused"]},
        {tag:"unused",type:"vless"},
        {tag:"other-section",type:"selector",outbounds:["shared"]},
        {tag:"shared",type:"vless"},
        {tag:"dns-detour",type:"vless"},
        {tag:"explicit-route",type:"vless"},
        {tag:"ui-download",type:"vless"}
    ],
    dns:{servers:[{detour:"dns-detour"}]},
    experimental:{clash_api:{external_ui_download_detour:"ui-download"}},
    route:{rules:[{type:"logical",rules:[{outbound:"explicit-route"}]}]}
};
let candidates={};
for(let o in config.outbounds) if(o.tag!="section" && o.tag!="other-section") candidates[o.tag]=true;
reachability.prune(config,candidates);
let live={};for(let o in config.outbounds)live[o.tag]=true;
for(let tag in ["section","group","chosen","chain","cycle","other-section","shared","dns-detour","explicit-route","ui-download"])
    if(!live[tag])die("reachable dependency was pruned: "+tag+"\n");
if(live.unused || live["unused-group"])die("unused server/group remains loaded\n");
'

cat >"$WORK_DIR/catalog.json" <<'JSON'
{"outbounds":[
 {"type":"vless","tag":"One","server":"one.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
 {"type":"vless","tag":"Two","server":"two.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
 {"type":"urltest","tag":"Provider group","outbounds":["One","Two"],"interval":"3m"}
]}
JSON
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/parser.uc" normalize-content \
    "$WORK_DIR/catalog.json" "$WORK_DIR/normalized.json"
mkdir -p "$WORK_DIR/subscriptions"
export FORKOP_VERSION=2.3.6
for section in filtered all; do
    cp "$WORK_DIR/normalized.json" "$WORK_DIR/subscriptions/$section-subscription-1.json"
    printf '%s\n' 'https://fixture.example/sub' >"$WORK_DIR/subscriptions/$section-subscription-1.url"
    printf 'INCY/2.3.6' >"$WORK_DIR/subscriptions/$section-subscription-1.user_agent"
done
for chosen in One Two; do
    cat >"$WORK_DIR/fixture.json" <<JSON
{"settings":{".name":"settings",".type":"settings","log_level":"warn"},"section":[
 {".name":"filtered",".type":"section","enabled":"1","action":"connection",
  "subscription_urls":["https://fixture.example/sub"],"urltest_enabled":"1",
  "urltest_filter_mode":"include","urltest_include_outbounds":["$chosen"]},
 {".name":"all",".type":"section","enabled":"1","action":"connection",
  "subscription_urls":["https://fixture.example/sub"]}
]}
JSON
    TMP_SUBSCRIPTION_FOLDER="$WORK_DIR/subscriptions" \
        ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/generator.uc" generate-config-fixture \
        "$WORK_DIR/fixture.json" "$WORK_DIR/$chosen.json" 127.0.0.1
done
ucode -e '
let fs=require("fs");
function closure(config,tag,seen) {
    if(seen[tag])return;seen[tag]=true;
    for(let o in config.outbounds)if(o.tag==tag)for(let member in o.outbounds||[])closure(config,member,seen);
}
for(let chosen in ["One","Two"]) {
    let cfg=json(fs.readfile(ARGV[0]+"/"+chosen+".json"));
    let cache=json(fs.readfile(ARGV[0]+"/"+chosen+".json.section-cache/filtered.json"));
    if(length(cache.urltestCandidateTags)!=2)die("full candidate catalog was lost\n");
    for(let tag in ["One","Two"])
        if(!cache.outboundMetadata.names[tag])die("excluded node unavailable for re-selection\n");
    let live={},filtered={},other={};
    for(let o in cfg.outbounds)live[o.tag]=o;
    closure(cfg,"filtered-out",filtered);closure(cfg,"all-out",other);
    if(!filtered[chosen] || live[chosen].type!="vless")die("filter re-enable did not instantiate the chosen server\n");
    let excluded=chosen=="One"?"Two":"One";
    if(live[excluded] || live["Provider group"])die("unused section server/provider group remains loaded\n");
    let other_leaves=0;
    for(let tag in other)if(live[tag] && live[tag].type=="vless")other_leaves++;
    if(other_leaves!=2)die("other section lost servers from the same subscription\n");
}
' "$WORK_DIR"
printf 'filtered outbound graph, catalog retention and re-enable checks passed\n'

# Priority must retain standby levels, not only its currently selected node.
cat >"$WORK_DIR/priority-catalog.json" <<'JSON'
{"outbounds":[
 {"type":"vless","tag":"One","server":"one.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
 {"type":"vless","tag":"Two","server":"two.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
 {"type":"vless","tag":"Three","server":"three.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"},
 {"type":"urltest","tag":"Provider group","outbounds":["One","Two","Three"],"interval":"3m"}
]}
JSON
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/parser.uc" normalize-content \
    "$WORK_DIR/priority-catalog.json" "$WORK_DIR/subscriptions/p-subscription-1.json"
printf '%s\n' 'https://fixture.example/sub' >"$WORK_DIR/subscriptions/p-subscription-1.url"
printf 'INCY/2.3.6' >"$WORK_DIR/subscriptions/p-subscription-1.user_agent"
for mode in Two Three mixed; do
    backup="$mode"
    extra=''
    if [ "$mode" = mixed ]; then
        backup=Two
        extra=',"urltest_enabled":"1","urltest_filter_mode":"include","urltest_include_outbounds":["Three"]'
    fi
    cat >"$WORK_DIR/priority-fixture.json" <<JSON
{"settings":{".name":"settings",".type":"settings","log_level":"warn"},
 "section":[{".name":"p",".type":"section","enabled":"1","action":"connection",
  "subscription_urls":["https://fixture.example/sub"]$extra}],
 "priority_group":[{".name":"pg",".type":"priority_group","section":"p","name":"Failover"}],
 "priority_level":[
  {".name":"primary",".type":"priority_level","group":"pg","name":"Primary","order":"0",
   "filter_mode":"include","include_outbounds":["One"]},
  {".name":"backup",".type":"priority_level","group":"pg","name":"Backup","order":"1",
   "filter_mode":"include","include_outbounds":["$backup"]},
  {".name":"direct",".type":"priority_level","group":"pg","name":"Direct","order":"2","direct":"1"}
 ]}
JSON
    TMP_SUBSCRIPTION_FOLDER="$WORK_DIR/subscriptions" \
        ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/generator.uc" generate-config-fixture \
        "$WORK_DIR/priority-fixture.json" "$WORK_DIR/priority-$mode.json" 127.0.0.1
done
ucode -e '
let fs=require("fs");
for(let mode in ["Two","Three","mixed"]) {
    let cfg=json(fs.readfile(ARGV[0]+"/priority-"+mode+".json"));
    let cache=json(fs.readfile(ARGV[0]+"/priority-"+mode+".json.section-cache/p.json"));
    let live={};for(let o in cfg.outbounds)live[o.tag]=o;
    let backup=mode=="Three"?"Three":"Two";
    let group=live["p-priority-pg-out"];
    for(let member in live["p-out"].outbounds)
        if(index(group.outbounds,member)>=0)die("Priority can be bypassed via a hidden member\n");
    if(!group || sprintf("%J",group.outbounds)!=sprintf("%J",["One",backup,"direct-out"]))
        die("Priority order/standby/direct fallback changed\n");
    for(let tag in ["One",backup,"direct-out"])
        if(!live[tag])die("Priority standby or dependency was pruned\n");
    if(live["Provider group"])die("unused provider probes remain in Priority section\n");
    let excluded=backup=="Two"?"Three":"Two";
    if(mode=="mixed") {
        if(!live.Three || !live["p-urltest-out"])die("URLTest/Priority union was not preserved\n");
    }
    else if(live[excluded])die("unused Priority candidate remains loaded\n");
    if(length(cache.urltestCandidateTags)!=3 || !cache.outboundMetadata.names[excluded])
        die("Priority lost full candidate catalog\n");
    let metadata=cache.priorityGroups["p-priority-pg-out"];
    if(!metadata || length(metadata.levels)!=3 || metadata.levels[1].outbounds[0]!=backup)
        die("Priority supervisor lost standby level metadata\n");
}
' "$WORK_DIR"
printf 'Priority standby levels, direct fallback, re-enable and URLTest union checks passed\n'

# The formerly fatal case: an entire second Priority group disappears,
# not just an empty standby level. Never guess which group was selected.
export TMP_SUBSCRIPTION_FOLDER="$WORK_DIR/subscriptions"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK_DIR/cache"
export FORKOP_UCI_STATE_FILE="$WORK_DIR/uci.state"
export FORKOP_RUNTIME_STATE_DIR="$WORK_DIR/state"
export FORKOP_SECTION_CACHE_DIR="$WORK_DIR/state/section-cache"
mkdir -p "$WORK_DIR/cache" "$FORKOP_SECTION_CACHE_DIR"
fixture="$WORK_DIR/priority-refresh.json"
snapshot="$WORK_DIR/selector-snapshot"
marker="$WORK_DIR/cache/.priority-omissions"
cat >"$fixture" <<'JSON'
{"settings":{".name":"settings",".type":"settings","log_level":"warn"},
 "section":[{".name":"p",".type":"section","enabled":"1","action":"connection",
  "subscription_urls":["https://fixture.example/sub"]}],
 "priority_group":[
  {".name":"wr",".type":"priority_group","section":"p","name":"WRultra1"},
  {".name":"pg",".type":"priority_group","section":"p","name":"Working"}],
 "priority_level":[
  {".name":"lost",".type":"priority_level","group":"wr","name":"Lost","order":"0",
   "filter_mode":"include","include_outbounds":["Missing"]},
  {".name":"active",".type":"priority_level","group":"pg","name":"Primary","order":"0",
   "filter_mode":"include","include_outbounds":["One"]},
  {".name":"standby",".type":"priority_level","group":"pg","name":"Backup","order":"1",
   "filter_mode":"include","include_outbounds":["Gone"]}
 ]}
JSON
generate() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/generator.uc" generate-config-fixture \
        "${1:-$fixture}" "$WORK_DIR/refresh.json" 127.0.0.1
}
reject() {
    local rc=0
    generate "$@" 2>"$WORK_DIR/error" || rc=$?
    [[ "$rc" == 2 ]] && grep -q "Priority group 'WRultra1'.*no usable proxy" "$WORK_DIR/error" ||
        { cat "$WORK_DIR/error" >&2; echo "expected strict rejection" >&2; exit 1; }
}
finish() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" finish-source-update "$1"
}
source="$TMP_SUBSCRIPTION_FOLDER/p-subscription-1.json"
txn="$TMP_SUBSCRIPTION_FOLDER/.update-rollback"
arm() {
    local key
    key=$(ucode -L "$FORKOP_LIB" -e 'print(require("xrust.rulesets").hash12("https://fixture.example/sub"));')
    mkdir -p "$txn"
    date +%s >"$txn/p.$key.timestamp"
}
publish() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" publish-section-cache "$WORK_DIR/refresh.json"
}
reject
printf '{"p-out":"p-priority-pg-out"}\n' >"$snapshot"
printf '{"p-out":["p-priority-wr-out","p-priority-pg-out"]}\n' >"$snapshot.groups"
# A legacy section cache lacks policy identity. A successful normal
# generation on the last known good feed seeds it without manual overrides.
echo '{"priorityGroups":{"p-priority-wr-out":{}}}' >"$FORKOP_SECTION_CACHE_DIR/p.json"
arm
FORKOP_REFRESH_SELECTORS="$snapshot" reject
finish rollback
cp "$source" "$WORK_DIR/current"
sed 's/Three/Missing/g' "$WORK_DIR/current" >"$source"
generate
publish
cp "$WORK_DIR/current" "$source"
export FORKOP_REFRESH_SELECTORS="$snapshot"
reject  # unrelated section refresh
arm
sed 's/Missing/Typo/' "$fixture" >"$WORK_DIR/typo.json"
reject "$WORK_DIR/typo.json"
echo '{"p-out":["p-priority-pg-out"]}' >"$snapshot.groups"
reject  # new group never applied
echo '{"p-out":["p-priority-pg-out","p-priority-wr-out"]}' >"$snapshot.groups"
for selected in p-priority-wr-out unknown One direct-out; do
    printf '{"p-out":"%s"}\n' "$selected" >"$snapshot"
    reject
done
printf '{"p-out":"p-priority-pg-out"}\n' >"$snapshot"
sed 's/"One"/"Absent"/' "$fixture" >"$WORK_DIR/all-empty.json"
reject "$WORK_DIR/all-empty.json"
sed 's/"include_outbounds":\["One"\]/"direct":"1"/' "$fixture" >"$WORK_DIR/direct-only.json"
reject "$WORK_DIR/direct-only.json"
generate
[[ ! -e "$marker" ]]
ucode -L "$FORKOP_LIB" -e '
let fs = require("fs"), policy = require("subscription.priority_omissions");
let cfg = json(fs.readfile(ARGV[0]));
let cache = json(fs.readfile(ARGV[0] + ".section-cache/p.json"));
let live = {};
for (let item in cfg.outbounds) live[item.tag] = item;
assert(live["p-out"].default == "p-priority-pg-out", "live choice not preserved");
assert(sprintf("%J", live["p-out"].outbounds) == sprintf("%J", ["p-priority-pg-out"]), "bypass introduced");
assert(!live.Two && !live.Three && !live["p-priority-wr-out"], "unexpected outbound");
assert(!cache.priorityGroups["p-priority-wr-out"] && !cache.outboundMetadata.names["p-priority-wr-out"], "stale metadata");
assert(length(cache.priorityGroups["p-priority-pg-out"].levels)==2, "empty standby level lost");
assert(!policy.matches({"p-out":"p-priority-wr-out"}) && policy.matches({"p-out":"p-priority-pg-out"}), "late selection race");
' "$WORK_DIR/refresh.json"
finish rollback
unset FORKOP_REFRESH_SELECTORS
reject
arm
FORKOP_REFRESH_SELECTORS="$snapshot" generate
finish commit
[[ -s "$marker" ]]
if grep -q 'fixture.example' "$marker"; then exit 1; fi
generate
sed 's/".name":"p",".type":"section"/".type":"section",".index":7,".name":"p"/' "$fixture" >"$WORK_DIR/reordered.json"
generate "$WORK_DIR/reordered.json"
sed 's/one.example/changed.example/' "$WORK_DIR/current" >"$source"
reject
cp "$WORK_DIR/current" "$source"
# Previously accepted, still missing: the omitted group is no longer live.
echo '{"p-out":["p-priority-pg-out"]}' >"$snapshot.groups"
arm
FORKOP_REFRESH_SELECTORS="$snapshot" reject "$WORK_DIR/typo.json"
FORKOP_REFRESH_SELECTORS="$snapshot" generate
finish commit
# Refuse an unverified stopped-service transaction when the generator
# cannot run. Keep both the last source and its accepted restart permit.
cp "$marker" "$WORK_DIR/before-stopped-update"
arm
cp "$source" "$txn/p-subscription-1.json"
sed 's/one.example/changed.example/' "$WORK_DIR/current" >"$source"
if FORKOP_LIB="$FORKOP_LIB" FORKOP_XRUST_BIN="$WORK_DIR/no-core" finish commit; then
    echo "unchecked replacement committed" >&2
    exit 1
fi
cmp "$WORK_DIR/current" "$source"
cmp "$WORK_DIR/before-stopped-update" "$marker"
generate
sed 's/"One"/"Two"/' "$fixture" >"$WORK_DIR/edited.json"
reject "$WORK_DIR/edited.json"
reject "$WORK_DIR/all-empty.json"
printf '{"p-out":"p-priority-wr-out"}\n' >"$snapshot"
FORKOP_REFRESH_SELECTORS="$snapshot" reject
sed 's/"Missing"/"Two"/' "$fixture" >"$WORK_DIR/recovered.json"
generate "$WORK_DIR/recovered.json"
[[ -s "$marker" ]] # generating a preview is not a publication
transaction="$FORKOP_SECTION_CACHE_DIR.reload.test"
runtime() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" "$@"; }
runtime publish-section-cache "$WORK_DIR/refresh.json" "$transaction"
[[ -s "$marker" ]]
runtime finish-section-cache "$transaction" restore
[[ -s "$marker" ]]
generate # an aborted full reload must leave the prior generation rebuildable
generate "$WORK_DIR/recovered.json"
runtime publish-section-cache "$WORK_DIR/refresh.json" "$transaction"
[[ -s "$marker" ]]
runtime finish-section-cache "$transaction" commit
[[ ! -e "$marker" ]]
reject
cp "$WORK_DIR/before-stopped-update" "$marker"
generate "$WORK_DIR/recovered.json"
publish
[[ ! -e "$marker" ]]
reject
printf 'Inactive Priority omission, safe restart and rollback checks passed\n'
