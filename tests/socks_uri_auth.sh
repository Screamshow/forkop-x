#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LIB=${FORKOP_LIB:-$ROOT/forkop/files/usr/lib}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

cat >"$WORK/links.txt" <<'URI'
socks5://same:same@equal.example:1080#equal
socks5://lab+one:qa%2Bone@plus.example:1080#plus
socks5://lab%3A%40host:p%2Fq%3Fr%23s%252B@[2001:db8::1]:1080#reserved
socks5://127.0.0.1:1081/?type=TCP&tls=false&display=tag#plain
URI

ucode -L "$LIB" "$LIB/subscription/parser.uc" normalize-uri-list \
    "$WORK/links.txt" "$WORK/subscription.json"
ucode -e '
    let fs = require("fs"), outbounds = json(fs.readfile(ARGV[0])).outbounds;
    assert(length(outbounds) == 4, "all SOCKS profiles must parse");
    assert(outbounds[0].username == "same" && outbounds[0].password == "same",
        "a password identical to the username must survive");
    assert(outbounds[1].username == "lab+one" && outbounds[1].password == "qa+one",
        "literal and escaped plus must survive");
    let reserved = outbounds[2];
    assert(reserved.server == "2001:db8::1" && reserved.server_port == 1080,
        "split the bracketed authority before decoding");
    assert(reserved.username == "lab:@host" && reserved.password == "p/q?r#s%2B",
        "split credentials at the literal colon and decode each field once");
    let plain = outbounds[3];
    assert(plain.username == null && plain.password == null,
        "leave optional credentials absent");
    let fixture = { settings: { ".name": "settings", ".type": "settings", dns_server: "1.1.1.1" },
        section: [{ ".name": "socks", ".type": "section", enabled: "1", action: "connection",
            domain_suffix: ["manual.example"], selector_proxy_links: [reserved.share_link, plain.share_link] },
        { ".name": "custom", ".type": "section", enabled: "1", action: "connection",
            domain_suffix: ["custom.example"], outbound_jsons: [sprintf("%J", {
                type: "socks", tag: "custom-proxy", server: "127.0.0.1", server_port: 1082
            })] },
        { ".name": "feed", ".type": "section", enabled: "1", action: "connection",
            domain_suffix: ["feed.example"], subscription_urls: ["https://feed.example/sub"],
            subscription_url_settings: "{\"https://feed.example/sub\":{\"user_agent\":\"Happ\"}}" }] };
    fs.writefile(ARGV[1], sprintf("%J", fixture));
' "$WORK/subscription.json" "$WORK/fixture.json"
mkdir -p "$WORK/cache"
cp "$WORK/subscription.json" "$WORK/cache/feed-subscription-1.json"
printf 'https://feed.example/sub' >"$WORK/cache/feed-subscription-1.url"
printf 'Happ' >"$WORK/cache/feed-subscription-1.user_agent"
: >"$WORK/cache/feed-subscription-1.hwid"

generate() {
    TMP_SUBSCRIPTION_FOLDER="$WORK/cache" \
    FORKOP_RUNTIME_STATE_DIR="$WORK/state" \
    TMP_SING_BOX_FOLDER="$WORK/singbox" \
    FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK/persistent" \
    FORKOP_LIB="$LIB" \
        ucode -L "$LIB" "$LIB/xrust/generator.uc" generate-config-fixture \
        "$1" "$WORK/runtime.json" 127.0.0.1 0 1 '' 0.0.46 0 0 0 '' "$2" >"$WORK/result" 2>&1
}

if generate "$WORK/fixture.json" 0; then
    echo 'The pinned Xrust client must reject the unsupported SOCKS profile' >&2
    exit 1
fi
grep -qi 'uses protocol socks, which is not included in Xrust' "$WORK/result" || {
    cat "$WORK/result" >&2
    exit 1
}

generate "$WORK/fixture.json" 1 || { cat "$WORK/result" >&2; exit 1; }
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let by_tag = {};
    for (let outbound in config.outbounds)
        by_tag[outbound.tag] = outbound;
    function members(section, domain) {
        let tag = section + "-out";
        assert(length(filter(config.route.rules, rule =>
            rule.outbound == tag && index(rule.domain_suffix || [], domain) >= 0)) == 1,
            "section route must use its SOCKS selector");
        let selector = by_tag[tag];
        assert(selector.type == "selector", "section must have a selector");
        let peers = filter(map(selector.outbounds, member => by_tag[member]), outbound => outbound.type == "socks");
        assert(length(peers) == length(selector.outbounds), "section must not fall back to another outbound");
        return peers;
    }
    let manual = members("socks", "manual.example");
    assert(length(manual) == 2, "both manual SOCKS5 links must be kept");
    assert(manual[0].version == "5" && manual[0].username == "lab:@host" &&
        manual[0].password == "p/q?r#s%2B", "manual credentials must reach the core unchanged");
    assert(manual[1].version == "5" && manual[1].username == null &&
        manual[1].password == null, "manual no-auth profile must stay unauthenticated");
    let custom = members("custom", "custom.example");
    assert(length(custom) == 1 && custom[0].server_port == 1082, "custom SOCKS5 outbound must be kept");
    let feed = members("feed", "feed.example");
    assert(length(feed) == 4 && length(filter(feed, o => o.username == "same" &&
        o.password == "same")) == 1, "SOCKS5 nodes and wrapped credentials must survive the subscription selector");
    assert(length(filter(feed, o => o.__forkop_socks_transport_checked != null)) == 0,
        "internal transport compatibility metadata must stay in the source cache");
    assert(index(["socks-out", "custom-out", "feed-out"], config.route.final) < 0,
        "traffic outside the matched sections must not use a SOCKS5 selector");
' "$WORK/runtime.json"
if [ -n "${RUST_X_BINARY:-}" ]; then
    "$RUST_X_BINARY" check -c "$WORK/runtime.json"
fi

ucode -e '
    let fs = require("fs"), payload = json(fs.readfile(ARGV[0]));
    for (let outbound in payload.outbounds)
        delete outbound.__forkop_socks_transport_checked;
    fs.writefile(ARGV[1], sprintf("%J", payload));
    payload.format = "clash-yaml";
    fs.writefile(ARGV[2], sprintf("%J", payload));
    payload.format = "sing-box-json";
    for (let outbound in payload.outbounds)
        outbound.__forkop_socks_transport_checked = true;
    fs.writefile(ARGV[3], sprintf("%J", payload));
' "$WORK/subscription.json" "$WORK/cache/feed-subscription-1.json" "$WORK/legacy-clash.json" "$WORK/legacy-xray.json"
generate "$WORK/fixture.json" 1 || { cat "$WORK/result" >&2; exit 1; }
for legacy in "$WORK/legacy-clash.json" "$WORK/legacy-xray.json"; do
    cp "$legacy" "$WORK/cache/feed-subscription-1.json"
    if generate "$WORK/fixture.json" 1; then
        echo 'Legacy flattened SOCKS cache must be refreshed before use' >&2
        exit 1
    fi
    grep -q 'refresh its subscription' "$WORK/result"
done

cat >"$WORK/clash.yaml" <<'YAML'
proxies:
  - {name: plain, type: socks5, server: plain.example, port: 1080}
  - name: chained
    type: socks5
    server: chained.example
    port: 1080
    dialer-proxy: plain
YAML
ucode -L "$LIB" "$LIB/subscription/parser.uc" normalize-clash-yaml \
    "$WORK/clash.yaml" "$WORK/cache/feed-subscription-1.json"
generate "$WORK/fixture.json" 1 || { cat "$WORK/result" >&2; exit 1; }
grep -q 'chained (requires a SOCKS5 detour' "$WORK/result"

ucode -e '
    let fs = require("fs");
    function socks(tag, server, options) {
        return { tag, protocol: "socks", settings: { servers: [{ address: server, port: 1080 }] }, ...options };
    }
    let profiles = [
        { outbounds: [socks("proxy", "plain.example", {})] },
        { outbounds: [socks("proxy", "old-nested.example", {
            settings: { address: "flat.example", port: 1081, user: "fixture", pass: "secret",
                servers: [{ address: "old-nested.example", port: 1080 }] }
        })] },
        { outbounds: [socks("proxy", "proxysettings.example", { proxySettings: { tag: "upstream" } }),
            socks("upstream", "upstream.example", {})] },
        { outbounds: [socks("proxy", "missing.example", {
            streamSettings: { sockopt: { dialerProxy: "unconverted" } }
        }), { tag: "unconverted", protocol: "freedom" }] },
        { outbounds: [socks("proxy", "legacy-sockopt.example", {
            sockopt: { dialerProxy: "missing" }
        })] },
        { outbounds: [socks("proxy", "masked.example", {
            streamSettings: { finalmask: { tcp: [{ type: "test-mask" }] } }
        })] }
    ];
    fs.writefile(ARGV[0], sprintf("%J", profiles));
' "$WORK/xray.json"
ucode -L "$LIB" "$LIB/subscription/parser.uc" normalize-content-validated \
    "$WORK/xray.json" "$WORK/cache/feed-subscription-1.json"
ucode -e '
    let candidates = json(require("fs").readfile(ARGV[0])).outbounds;
    let by_server = {};
    for (let outbound in candidates)
        by_server[outbound.server] = outbound;
    assert(by_server["proxysettings.example"].detour == by_server["upstream.example"].tag,
        "preserve Xray proxySettings references with normalized tags");
    assert(by_server["missing.example"].detour == "unconverted" &&
        by_server["legacy-sockopt.example"].detour == "missing",
        "preserve unresolved Xray dialerProxy references");
    let flat = by_server["flat.example"];
    assert(flat.server_port == 1081 && flat.username == "fixture" && flat.password == "secret" &&
        !by_server["old-nested.example"], "flat Xray SOCKS settings take precedence");
    assert(!by_server["masked.example"], "never flatten a masked SOCKS profile to plaintext");
' "$WORK/cache/feed-subscription-1.json"
generate "$WORK/fixture.json" 1 || { cat "$WORK/result" >&2; exit 1; }
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let socks = filter(config.outbounds, outbound => outbound.type == "socks");
    for (let outbound in socks)
        assert(index(["proxysettings.example", "missing.example", "legacy-sockopt.example",
            "masked.example"], outbound.server) < 0, "configured an unsupported provider proxy");
    assert(length(filter(socks, outbound => outbound.server == "plain.example")) == 1,
        "keep the independently usable plain SOCKS5 profile");
' "$WORK/runtime.json"

ucode -e '
    let fs = require("fs"), fixture = json(fs.readfile(ARGV[0]));
    let feed = fixture.section[2];
    let transit = { ".name": "transit", ".type": "section", enabled: "1",
        action: "outbound", outbound_json: "{\"type\":\"direct\"}" };
    let valid = { type: "vless", tag: "healthy", server: "healthy.example", server_port: 443,
        uuid: "12345678-1234-1234-1234-123456789abc" };
    fs.writefile(ARGV[1], sprintf("%J", { outbounds: [
        valid, { type: "socks", tag: "plain", server: "plain.example", server_port: 1080 },
        { type: "socks", tag: "bad", server: "bad.example" },
        { ...valid, tag: "dependent", server: "dependent.example", detour: "plain" }
    ] }));
    fixture.section = [transit, feed];
    fs.writefile(ARGV[2], sprintf("%J", fixture));
    feed.outbound_detour_enabled = "1";
    feed.outbound_detour_section = "transit";
    fs.writefile(ARGV[3], sprintf("%J", fixture));
    feed.selector_proxy_links = ["socks5://127.0.0.1:1080"];
    fs.writefile(ARGV[4], sprintf("%J", fixture));
' "$WORK/fixture.json" "$WORK/mixed-feed.json" "$WORK/mixed-fixture.json" "$WORK/cascade.json" "$WORK/manual-cascade.json"
ucode -L "$LIB" "$LIB/subscription/parser.uc" normalize-content-validated "$WORK/mixed-feed.json" "$WORK/cache/feed-subscription-1.json"
generate "$WORK/mixed-fixture.json" 1 || { cat "$WORK/result" >&2; exit 1; }
grep -q 'bad (requires a valid SOCKS5 server address and port)' "$WORK/result"
generate "$WORK/cascade.json" 1 || { cat "$WORK/result" >&2; exit 1; }
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let healthy = filter(config.outbounds, outbound => outbound.server == "healthy.example");
    assert(length(healthy) == 1 && healthy[0].detour == "transit-out",
        "healthy subscription sibling must keep the section detour");
    assert(!length(filter(config.outbounds, outbound => outbound.type == "socks" ||
        outbound.server == "dependent.example")), "prune SOCKS5 and nodes that depend on it");
' "$WORK/runtime.json"
if [ -n "${RUST_X_BINARY:-}" ]; then
    "$RUST_X_BINARY" check -c "$WORK/runtime.json"
fi
if generate "$WORK/manual-cascade.json" 1; then
    echo 'Manually configured SOCKS5 must reject an unsupported section detour' >&2
    exit 1
fi
grep -q 'requires a SOCKS5 detour' "$WORK/result"

cp "$WORK/subscription.json" "$WORK/cache/feed-subscription-1.json"

for spec in 'socks4a://127.0.0.1:1080' 'socks5://user@127.0.0.1:1080' \
    'socks5://:@127.0.0.1:1080' 'socks5://127.0.0.1:1080?security=tls' \
    'socks5://127.0.0.1:1080?type=ws&type=tcp' 'socks5://127.0.0.1:1080?transport=grpc' \
    'socks5://127.0.0.1:1080?DialerProxy=upstream' 'socks5://127.0.0.1:1080/tunnel'; do
    ucode -e '
        let fs = require("fs"), fixture = json(fs.readfile(ARGV[0]));
        fixture.section = [fixture.section[0]];
        fixture.section[0].selector_proxy_links = [ARGV[2]];
        fs.writefile(ARGV[1], sprintf("%J", fixture));
    ' "$WORK/fixture.json" "$WORK/invalid.json" "$spec"
    if generate "$WORK/invalid.json" 1; then
        echo 'Invalid SOCKS configuration was accepted' >&2
        exit 1
    fi
done

echo 'PASS: SOCKS5 URI credentials, sections, core capability, transport options and subscription detours'
