#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lib="$root/forkop/files/usr/lib"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export FORKOP_VERSION="${FORKOP_VERSION:-3.1.7}"
export TMP_SUBSCRIPTION_FOLDER="$work/subscriptions"
export FORKOP_SUBSCRIPTION_METADATA_DIR="$work/metadata"
mkdir -p "$TMP_SUBSCRIPTION_FOLDER"

ucode -e '
function node(tag, address) {
    return {Protocol: "vless", Tag: tag, Settings: {vnext: [{address: address || "edge.example", port: 443,
        users: [{id: "00000000-0000-4000-8000-000000000001", encryption: "none"}]}]}};
}
function detoured(tag, detour) {
    return { ...node(tag), StreamSettings: { Sockopt: { DialerProxy: detour } } };
}
function http_block(tag) {
    return { Protocol: "blackhole", Tag: tag, Settings: { Response: { Type: "http" } } };
}
printf("%J\n", [ {
    Outbounds: [node("edge-2"), node("edge-10"), node("watch-only"), node("unreferenced"),
        detoured("through-reject", "reject"),
        { ...node("through-reject-legacy"), ProxySettings: { Tag: "reject" } },
        { ...node("through-reject-missing"), ProxySettings: { Tag: "absent" } },
        {Protocol: "freedom", Tag: "direct"}, {Protocol: "freedom", Tag: "direct-1"},
        {Protocol: "freedom", Tag: "exit", Settings: {TargetStrategy: "AsIs", DomainStrategy: "UseIPv4"}},
        {Protocol: "freedom", Tag: "exit-legacy", Settings: {DomainStrategy: "AsIs"}},
        {Protocol: "freedom", Tag: "exit-ipv6", Settings: {TargetStrategy: "UseIPv6", DomainStrategy: "AsIs"}},
        {Protocol: "blackhole", Tag: "reject", Settings: {Response: {Type: "none"}}},
        {Protocol: "freedom", Tag: "redirect", Settings: {Redirect: "127.0.0.1:8080"}}],
    BurstObservatory: {
        SubjectSelector: ["edge-2", "watch-"],
        pingCONFIG: {URL: "https://probe.example/check", Connectivity: "https://probe.example/up",
            Sampling: 4, Interval: "42s", Timeout: "2700ms", HTTPMethod: "GET"}
    },
    Routing: {Balancers: [
        {tag: "cyclic", selector: "edge,edge-", strategy: {type: "roundRobin"}},
        {tag: "random", selector: ["edge"], fallbacktag: "exit"},
        {tag: "forced-direct", selector: ["EDGE"], fallbackTag: "direct"},
        {tag: "named-direct", selector: ["EDGE"], fallbackTag: "direct-1"},
        {tag: "empty", selector: ["EDGE"], fallbackTag: "reject", strategy: {type: "roundRobin"}},
        {tag: "old-freedom", selector: ["EDGE"], fallbackTag: "exit-legacy"},
        {tag: "custom-freedom", selector: ["EDGE"], fallbackTag: "exit-ipv6"},
        {tag: "with-detour", selector: ["through-reject"]},
        {tag: "missing", selector: ["edge-2"], fallbackTag: "redirect"},
        {Tag: "stable", Selector: ["edge"], FALLBACKTAG: "reject", Strategy: {
            Type: "leastLoad", Settings: {Costs: [{Match: "edge-([0-9]+)", Regexp: true, Value: 4}],
                Expected: 2, Baselines: ["1ms", "10ms"], maxRtt: "1s250ms", Tolerance: 0.25}
        }}
    ]}
}, {
    remarks: "quickest", outbounds: [node("edge-2"), node("edge-10")],
    OBSERVATORY: {subjectselector: ["edge"], probeUrl: "http://probe.example/head", ProbeInterval: "3s",
        EnableConcurrency: true},
    burstObservatory: {subjectSelector: ["edge-2"], pingConfig: {interval: "60s"}},
    routing: {balancers: [{tag: "ping", selector: ["edge"], strategy: {type: "leastPing"}}]}
}, {
    Outbounds: [node("legacy-fallback", "legacy-fallback.example"), detoured("unsafe-candidate", "http-fallback"),
        detoured("unsafe-dependent", "unsafe-candidate"), http_block("http-fallback")],
    routing: {balancers: [{tag: "missing-fallback", selector: ["unsafe-"], fallbacktag: "http-fallback"}]}
}, {
    Outbounds: [http_block("http-default"), node("legacy-default", "legacy-default.example")],
    routing: {balancers: [{tag: "missing-default", selector: ["unmatched"]}]}
}, {
    remarks: "Paris",
    Outbounds: [{Protocol: "freedom", Tag: "Paris"}, node("proxy", "paris.example")]
}, {
    remarks: "Fallback no members",
    Outbounds: [node("orig-first", "original-first.example"), node("real-fallback", "real-fallback.example")],
    routing: {balancers: [{tag: "available-fallback", selector: ["unmatched"], fallbackTag: "real-fallback"}]}
}, {
    remarks: "Default no members",
    Outbounds: [node("real-default", "real-default.example")],
    routing: {balancers: [{tag: "available-default", selector: ["unmatched"]}]}
}, {
    remarks: "Renamed Direct",
    outbounds: [node("renamed-first"), {protocol: "freedom", tag: "direct"}],
    routing: {balancers: [{tag: "renamed", selector: ["unmatched"], fallbackTag: "direct"}]}
} ]);
' > "$work/xray.json"

source_cache="$TMP_SUBSCRIPTION_FOLDER/proxy-subscription-1"
url="https://provider.example/sub"
ucode -L "$lib" "$lib/subscription/parser.uc" normalize-content-validated "$work/xray.json" "$source_cache.json"
printf '%s\n' "$url" > "$source_cache.url"
printf 'INCY/%s' "${FORKOP_VERSION%%-canary.*}" > "$source_cache.user_agent"
cat > "$work/settings.json" <<'JSON'
{
  "settings": {".name":"settings", ".type":"settings", "dns_server":"1.1.1.1"},
  "section": [{".name":"proxy", ".type":"section", "enabled":"1", "action":"connection",
    "subscription_urls":["https://provider.example/sub"],
    "subscription_url_settings":"{\"https://provider.example/sub\":{\"prefix_nodes\":\"1\",\"node_prefix\":\"Feed\"}}"
  }]
}
JSON

generate() {
    ucode -L "$lib" "$lib/xrust/generator.uc" generate-config-fixture \
        "${3:-$work/settings.json}" "$1" 127.0.0.1 0 1 '' '' 1 0 0 "$2"
}

generate "$work/native.json" routing.xray-balancer
generate "$work/legacy.json" ''

ucode -e '
let fs = require("fs");
let native = json(fs.readfile(ARGV[0]));
let legacy = json(fs.readfile(ARGV[1]));
let nodes = {};
for (let node in native.outbounds)
    nodes[node.tag] = node;

let cyclic = nodes["Feed cyclic"];
let random = nodes["Feed random"];
let stable = nodes["Feed stable"];
let quickest = nodes["Feed quickest"];
assert(cyclic?.strategy?.type == "roundRobin" && random?.strategy?.type == "random" &&
    stable?.strategy?.type == "leastLoad" && quickest?.strategy?.type == "leastPing", "strategy conversion");
for (let group in [cyclic, random, stable, quickest]) {
    assert(group.type == "xray_balancer" && length(group.outbounds) == 2, "native group type and membership");
    assert(group.outbound_names[0] == "edge-10" && group.outbound_names[1] == "edge-2", "Xray tag ordering");
    for (let tag in group.outbounds)
        assert(substr(tag, 0, 5) == "Feed " && nodes[tag]?.type == "vless", "runtime tag remapping");
    assert(group.routing_mark == null, "balancers must not inherit dialer fields");
}
assert(cyclic.default == cyclic.outbounds[1] && !cyclic.observatory, "separate implicit default and explicit fallback");
assert(nodes[random.fallback]?.type == "direct" && nodes[stable.fallback]?.type == "block", "explicit built-in fallbacks");
assert(nodes[nodes["Feed forced-direct"].fallback]?.type == "block" &&
    nodes[nodes["Feed Renamed Direct"].fallback]?.type == "block",
    "fresh imports block literal direct fallbacks even after a parser tag collision");
assert(nodes[nodes["Feed named-direct"].fallback]?.type == "direct",
    "a provider tag resembling a renamed direct tag keeps its original fallback");
assert(nodes[nodes["Feed old-freedom"].fallback]?.type == "direct" &&
    nodes[nodes["Feed custom-freedom"].fallback]?.type == "block" && !nodes["Feed exit-ipv6"],
    "freedom targetStrategy overrides the legacy domainStrategy without losing plain legacy freedom");
let empty = nodes["Feed empty"];
assert(empty?.type == "xray_balancer" && length(empty.outbounds) == 0 && empty.fallback == stable.fallback,
    "zero case-sensitive matches still use a fallback");
let missing = nodes["Feed missing"];
assert(missing?.type == "xray_balancer" && nodes[missing.fallback]?.type == "block" &&
    missing.fallback != stable.fallback && nodes["Feed redirect"] == null,
    "an unsupported fallback must not become unrestricted direct");
let missing_fallback = nodes["Feed missing-fallback"];
let missing_default = nodes["Feed missing-default"];
assert(missing_fallback?.type == "xray_balancer" && length(missing_fallback.outbounds) == 0 &&
    nodes[missing_fallback.fallback]?.type == "block" && !nodes["Feed legacy-fallback"] &&
    !nodes["Feed unsafe-candidate"] && !nodes["Feed unsafe-dependent"],
    "an empty group with an unavailable explicit fallback must close even after pruning its detour chain");
assert(missing_default?.type == "xray_balancer" && length(missing_default.outbounds) == 0 &&
    nodes[missing_default.default]?.type == "block" && !nodes["Feed legacy-default"],
    "an empty group with an unavailable first outbound must close");
let denied_group = nodes["Feed with-detour"];
assert(join(",", denied_group.outbound_names) == "through-reject,through-reject-legacy",
    "skip the VLESS member whose mandatory legacy detour cannot be resolved");
for (let tag in denied_group.outbounds)
    assert(nodes[tag]?.type == "block" && nodes[tag].server == null,
        "both dialerProxy and proxySettings VLESS chains through blackhole must block");
assert(nodes["Feed Paris"]?.type == "vless" && !nodes["Feed Paris-1"],
    "an unused builtin must not reserve a profile name outside balancer configurations");
let available_fallback = nodes["Feed Fallback no members"];
let available_default = nodes["Feed Default no members"];
assert(available_fallback?.type == "xray_balancer" && !length(available_fallback.outbounds) &&
    nodes[available_fallback.fallback]?.server == "real-fallback.example" &&
    !length(filter(native.outbounds, node => node.server == "original-first.example")),
    "native empty group dispatches to the exact explicit fallback");
assert(available_default?.type == "xray_balancer" && !length(available_default.outbounds) &&
    nodes[available_default.default]?.server == "real-default.example" &&
    !(available_default.default in nodes["proxy-out"].outbounds),
    "the first provider outbound stays available to an empty group without becoming a selectable native proxy");
assert(random.observatory == stable.observatory && stable.observatory != quickest.observatory &&
    length(keys(native.xray_observatories)) == 2, "shared observer per Xray profile");
let burst = native.xray_observatories[stable.observatory];
let simple = native.xray_observatories[quickest.observatory];
assert(burst.type == "burst" && burst.outbounds[0] == stable.outbounds[1] &&
    burst.outbounds[1] == "Feed watch-only", "burst subject selectors are independent of group membership");
assert(burst.pingConfig.sampling == 4 && burst.pingConfig.interval == "42s" &&
    burst.pingConfig.timeout == "2700ms" && burst.pingConfig.httpMethod == "GET" &&
    burst.pingConfig.connectivity == "https://probe.example/up" &&
    burst.pingConfig.destination == "https://probe.example/check", "burst probe options");
assert(simple.type == "simple" && simple.outbounds[0] == quickest.outbounds[0] &&
    simple.probeURL == "http://probe.example/head" && simple.probeInterval == "3s" &&
    simple.enableConcurrency, "simple observer takes precedence with both observers present");
let settings = stable.strategy.settings;
assert(settings.expected == 2 && settings.baselines[1] == "10ms" && settings.maxRTT == "1s250ms" &&
    settings.tolerance == 0.25 && settings.costs[0].regexp && settings.costs[0].value == 4 &&
    settings.costs[0].match == "edge-([0-9]+)",
    "leastLoad settings conversion");
assert(nodes["Feed unreferenced"] == null && !("Feed watch-only" in nodes["proxy-out"].outbounds),
    "observer-only dependencies must stay hidden");
assert(legacy.xray_observatories == null, "older cores must not receive the new schema");
let legacy_groups = 0;
let legacy_nodes = {};
for (let node in legacy.outbounds) {
    if (node.type == "urltest")
        legacy_groups++;
    assert(node.type != "xray_balancer" && node.__forkop_xray_balancer == null, "old Xrust group compatibility");
    legacy_nodes[node.tag] = node;
}
assert(legacy_groups == 5, "old Xrust retains the provider URLTest groups with usable members");
assert(legacy_nodes["Feed legacy-fallback"]?.type == "vless" && legacy_nodes["Feed legacy-default"]?.type == "vless",
    "old Xrust keeps the previous profile fallback when the native empty group is unavailable");
let legacy_selector = legacy_nodes["proxy-out"].outbounds;
assert(legacy_nodes["Feed Fallback no members"]?.server == "original-first.example" &&
    legacy_nodes["Feed Default no members"]?.server == "real-default.example" &&
    "Feed Fallback no members" in legacy_selector && "Feed Default no members" in legacy_selector,
    "old Xrust picks the original primary profile and display tag when a native fallback or default exists");
' "$work/native.json" "$work/legacy.json"

ucode -e '
let fixture = json(require("fs").readfile(ARGV[0]));
fixture.settings.subscription_exclude_regex = ["^reject$"];
printf("%J\n", fixture);
' "$work/settings.json" > "$work/filtered-settings.json"
generate "$work/filtered.json" routing.xray-balancer "$work/filtered-settings.json"
ucode -e '
let config = json(require("fs").readfile(ARGV[0]));
let nodes = {};
for (let node in config.outbounds) nodes[node.tag] = node;
assert(!nodes["Feed reject"] && nodes[nodes["Feed stable"].fallback]?.type == "block",
    "filtering the original block must keep the balancer closed through a generated block");
let denied = nodes[nodes["Feed with-detour"]?.outbounds[0]];
assert(denied?.type == "block" && denied.detour == null,
    "filtering a provider detour must not make its dependent dial directly");
' "$work/filtered.json"

ucode -e '
let fixture = json(require("fs").readfile(ARGV[0]));
fixture.section[0].outbound_detour_enabled = "1";
fixture.section[0].outbound_detour_section = "transit";
push(fixture.section, {
    ".name": "transit", ".type": "section", enabled: "1",
    action: "outbound", outbound_json: "{\"type\":\"direct\"}"
});
printf("%J\n", fixture);
' "$work/settings.json" > "$work/cascade-settings.json"
generate "$work/cascade.json" routing.xray-balancer "$work/cascade-settings.json"
ucode -e '
let config = json(require("fs").readfile(ARGV[0]));
let nodes = {};
for (let node in config.outbounds) nodes[node.tag] = node;
let freedom = nodes[nodes["Feed random"].fallback];
assert(freedom.type == "selector" && length(freedom.outbounds) == 1 &&
    freedom.outbounds[0] == "transit-out" && freedom.default == "transit-out" && freedom.detour == null,
    "a cascaded provider freedom outbound must send traffic through the section detour");
assert(nodes[nodes["Feed stable"].fallback].type == "block", "cascade must preserve provider block behavior");
assert(!length(nodes["Feed stable"].outbounds) && !length(nodes["Feed random"].outbounds) &&
    !length(filter(config.outbounds, node => node.type == "vless")),
    "an empty cascaded group must use only its usable fallback instead of dialing VLESS directly");
' "$work/cascade.json"

ucode -e '
let fixture = json(require("fs").readfile(ARGV[0]));
let section = fixture.section[0];
section.subscription_url_settings = sprintf("%J", {
    [section.subscription_urls[0]]: {include_urltest_groups: "0"}
});
printf("%J\n", fixture);
' "$work/settings.json" > "$work/no-groups-settings.json"
generate "$work/no-groups.json" routing.xray-balancer "$work/no-groups-settings.json"
ucode -e '
let config = json(require("fs").readfile(ARGV[0]));
assert(config.xray_observatories == null, "disabled provider groups must not leave an observer running");
for (let node in config.outbounds) {
    assert(node.type != "xray_balancer" && node.type != "block" &&
        node.tag != "watch-only" && node.tag != "exit" && node.tag != "exit-legacy",
        "observer-only and fallback-only outbounds must not outlive the provider groups");
    if (node.tag == "proxy-out")
        assert("edge-2" in node.outbounds && "edge-10" in node.outbounds, "provider members remain selectable");
}
' "$work/no-groups.json"

if [ -n "${FORKOP_XRUST_BIN:-}" ]; then
    "$FORKOP_XRUST_BIN" check -c "$work/native.json"
    "$FORKOP_XRUST_BIN" check -c "$work/cascade.json"
    "$FORKOP_XRUST_BIN" check -c "$work/filtered.json"
fi

# Exercise a canary.1 cache through the same generator, before the next refresh.
ucode -e '
let fs = require("fs");
let payload = json(fs.readfile(ARGV[0]));
for (let o in payload.outbounds)
    if (o.__forkop_xray_balancer)
        delete o.__forkop_xray_balancer.block_direct_fallback;
fs.writefile(ARGV[0], sprintf("%J\n", payload));
' "$source_cache.json"
generate "$work/cached.json" routing.xray-balancer
ucode -e '
let config = json(require("fs").readfile(ARGV[0]));
let nodes = {};
for (let node in config.outbounds) nodes[node.tag] = node;
for (let group in ["forced-direct", "Renamed Direct", "named-direct"])
    assert(nodes[nodes["Feed " + group]?.fallback]?.type == "block", "old cache closes literal or ambiguous direct: " + group);
assert(nodes[nodes["Feed random"]?.fallback]?.type == "direct", "old cache keeps an unambiguous named fallback");
' "$work/cached.json"

ucode -e '
let fs = require("fs");
let node = {
    protocol: "vless", tag: "Case-Sensitive",
    settings: {vnext: [{address: "Edge.example", port: 443,
        users: [{id: "00000000-0000-4000-8000-000000000001", encryption: "none"}]}]},
    streamSettings: {security: "TLS", network: "WS",
        tlsSettings: {serverName: "Fixture.example", alpn: ["http/1.1"]},
        wsSettings: {path: "/Fixture", headers: {"X-Fixture-Token": "CaseValue", Host: "Host.example"}}}
};
let mixed = {
    Protocol: node.protocol, Tag: node.tag,
    Settings: {VNext: [{Address: node.settings.vnext[0].address, Port: 443,
        Users: [{ID: node.settings.vnext[0].users[0].id, Encryption: "none"}]}]},
    StreamSettings: {Security: "TLS", Network: "websocket",
        TLSSettings: {ServerName: "Fixture.example", ALPN: ["http/1.1"]},
        WSSettings: {Path: "/Fixture", Host: "Host.example",
            Headers: {host: "ignored.example", "X-Fixture-Token": "CaseValue"}}}
};
for (let item in [["canonical", {outbounds: [node]}],
    ["mixed-stream", {Outbounds: [{...node, streamSettings: null, StreamSettings: mixed.StreamSettings}]}],
    ["mixed", {Outbounds: [mixed]}],
    ["unsupported", {Outbounds: [
        {...mixed, Tag: "bad-security", StreamSettings: {Security: "unsupported"}},
        {...mixed, Tag: "bad-transport", StreamSettings: {Network: "kcp"}},
        {...mixed, Tag: "bad-settings", StreamSettings: {Network: "ws", WSSettings: []}},
        mixed
    ]}]])
    fs.writefile(ARGV[0] + "/" + item[0] + "-stream.json", sprintf("%J\n", item[1]));
' "$work"
for variant in canonical mixed-stream mixed unsupported; do
    ucode -L "$lib" "$lib/subscription/parser.uc" normalize-content-validated \
        "$work/$variant-stream.json" "$work/$variant-normalized.json" 2>"$work/$variant.stderr"
done
ucode -e '
let fs = require("fs");
let canonical = json(fs.readfile(ARGV[0])).outbounds[0];
let mixed = json(fs.readfile(ARGV[1])).outbounds[0];
let mixed_stream = json(fs.readfile(ARGV[2])).outbounds[0];
let unsupported = json(fs.readfile(ARGV[3])).outbounds;
assert(mixed.tag == "Case-Sensitive" && mixed.server == "Edge.example", "tag and server retain their case");
assert(mixed.tls?.enabled && mixed.tls.server_name == "Fixture.example" && mixed.tls.alpn[0] == "http/1.1",
    "mixed-case Xray stream retains TLS, SNI and ALPN");
assert(mixed.transport?.type == "ws" && mixed.transport.path == "/Fixture" &&
    mixed.transport.headers.Host == "Host.example" && mixed.transport.headers["X-Fixture-Token"] == "CaseValue",
    "mixed-case Xray stream retains WebSocket path and request headers");
assert(sprintf("%J", mixed) == sprintf("%J", canonical), "Xray field case does not change the normalized node");
assert(sprintf("%J", mixed_stream) == sprintf("%J", canonical), "Xray JSON must retain the nested stream settings across case changes");
assert(length(unsupported) == 1 && unsupported[0].tag == mixed.tag,
    "unconvertible explicit Xray security and transport settings must not become plain connections");
' "$work/canonical-normalized.json" "$work/mixed-normalized.json" "$work/mixed-stream-normalized.json" "$work/unsupported-normalized.json"
grep -Fq 'unsupported stream security' "$work/unsupported.stderr"
grep -Fq 'unsupported stream transport' "$work/unsupported.stderr"
grep -Fq 'invalid stream transport settings' "$work/unsupported.stderr"

cp "$work/mixed-normalized.json" "$source_cache.json"
generate "$work/mixed-stream-runtime.json" routing.xray-balancer
ucode -e '
let config = json(require("fs").readfile(ARGV[0]));
let outbound = filter(config.outbounds, node => node.tag == "Feed Case-Sensitive")[0];
assert(outbound?.tls?.server_name == "Fixture.example" && outbound.transport?.type == "ws" &&
    outbound.transport.path == "/Fixture" && outbound.transport.headers["X-Fixture-Token"] == "CaseValue",
    "generated Xrust outbound retains imported WSS settings");
' "$work/mixed-stream-runtime.json"
if [ -n "${FORKOP_XRUST_BIN:-}" ]; then
    "$FORKOP_XRUST_BIN" check -c "$work/mixed-stream-runtime.json"
fi

ucode -e '
function node(tag, port) {
    return {protocol: "vless", tag, settings: {vnext: [{address: "same.example", port,
        users: [{id: "00000000-0000-4000-8000-000000000001", encryption: "none"}]}]}};
}
printf("%J\n", [
    {remarks: "Automatic", outbounds: [node("proxy", 443), node("proxy-2", 8443)],
        routing: {balancers: [{tag: "auto", selector: ["proxy"], strategy: {type: "leastPing"}}]}},
    {remarks: "Berlin", outbounds: [node("proxy", 443)]}
]);
' > "$work/alias-feed.json"
alias_cache="$TMP_SUBSCRIPTION_FOLDER/proxy-subscription-2"
ucode -L "$lib" "$lib/subscription/parser.uc" normalize-content-validated \
    "$work/alias-feed.json" "$alias_cache.json"
alias_url=https://alias.example/sub
printf '%s\n' "$alias_url" > "$alias_cache.url"
printf 'INCY/%s' "${FORKOP_VERSION%%-canary.*}" > "$alias_cache.user_agent"

for variant in all named-exclusion saved-tag mixed-groups; do
    ucode -e '
let fixture = json(require("fs").readfile(ARGV[0]));
let section = fixture.section[0];
push(section.subscription_urls, ARGV[1]);
let source_settings = json(section.subscription_url_settings);
source_settings[ARGV[1]] = {prefix_nodes: "1", node_prefix: "Second"};
section.subscription_url_settings = sprintf("%J", source_settings);
let local = {".name": "local", ".type": "urltest", section: "proxy", name: "Local"};
if (ARGV[2] == "named-exclusion") {
    local.filter_mode = "exclude";
    local.exclude_outbounds = ["Second Berlin"];
}
if (ARGV[2] == "saved-tag") {
    local.filter_mode = "include";
    local.include_regex = ["^Second proxy$"];
}
fixture.urltest = [local];
if (ARGV[2] == "mixed-groups")
    push(fixture.urltest, { ...local, ".name": "saved", name: "Saved tag", filter_mode: "include",
        include_regex: ["^Second proxy$"] });
printf("%J\n", fixture);
' "$work/settings.json" "$alias_url" "$variant" > "$work/alias-settings.json"
    generate "$work/alias-runtime.json" routing.xray-balancer "$work/alias-settings.json"
    ucode -e '
let config = json(require("fs").readfile(ARGV[0]));
let nodes = {};
for (let outbound in config.outbounds) nodes[outbound.tag] = outbound;
let automatic = nodes["Second Automatic"];
let selector = nodes["proxy-out"].outbounds;
let local = nodes["proxy-urltest-local-out"].outbounds;
assert(automatic.type == "xray_balancer" && length(automatic.outbounds) == 2 &&
    ("Second proxy" in automatic.outbounds) && ("Second proxy-2" in automatic.outbounds) &&
    ("Second Automatic" in selector), "provider balancer retains its original members and remains selectable");
if (ARGV[1] == "saved-tag") {
    assert(length(local) == 1 && local[0] == "Second proxy", "saved regex matches the original member name");
} else {
    let has_named = ARGV[1] != "named-exclusion";
    assert(("Second Berlin" in selector) == has_named &&
        !("Second proxy" in selector) && ("Second proxy-2" in selector) &&
        ("Second Berlin" in local) == has_named &&
        !("Second proxy" in local) && ("Second proxy-2" in local),
        "local URLTest prefers the named copy, respects exclusion and keeps the distinct port");
    if (ARGV[1] == "mixed-groups") {
        let saved = nodes["proxy-urltest-saved-out"].outbounds;
        assert(length(saved) == 1 && saved[0] == "Second proxy", "selector deduplication preserves the second URLTest");
    }
}
' "$work/alias-runtime.json" "$variant"
done

printf 'Xray balancer import checks passed\n'
