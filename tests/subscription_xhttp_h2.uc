let fs = require("fs");
let parser = require("subscription.parser");
let share_link = require("subscription.share_link");
let work = ARGV[0];
let input = work + "/input.json";
let output = work + "/output.json";
let account = { id: "00000000-0000-4000-8000-000000000001", encryption: "none" };
let endpoint = { address: "proxy.audit.invalid", port: 443 };

function node(tag, settings, tls, sockopt, vnext) {
    return {
        tag, protocol: "vless",
        settings: vnext ? { vnext: [{ ...endpoint, users: [account] }] } : { ...endpoint, ...account },
        streamSettings: { network: "xhttp", security: "tls",
            tlsSettings: { alpn: ["h2"], ...(tls || {}) }, xhttpSettings: { mode: "stream-up", ...settings }, sockopt }
    };
}

function incoming(nodes, routing) {
    fs.writefile(input, sprintf("%J", { outbounds: nodes, routing }));
}

function normalized() {
    let value = parser.normalize_content_value(input, output);
    assert(value != null, "normalization failed");
    return value;
}

function rejected(nodes, diagnostic, routing) {
    incoming(nodes, routing);
    let before = fs.readfile(output);
    let error = "";
    let result = parser.normalize_content_value(input, output, message => { error = message; });
    assert(result == null && index(error, diagnostic) >= 0, "missing failure for " + diagnostic);
    assert(fs.readfile(output) === before, "failed import changed the previous result");
    assert(index(error, account.id) < 0 && index(error, endpoint.address) < 0,
        "configuration contents leaked in an import error");
}

let upload = { MaxReceiveBufferPerStream: 1048576, SendPingTimeout: 2000000000, MaxEncoderHeaderTableSize: 4096,
    MaxConcurrentStreams: -1, PermitProhibitedCipherSuites: true, StrictMaxConcurrentRequests: true };
let download = { MaxReceiveBufferPerStream: 32768, MaxReadFrameSize: 32768 };
let split = {
    address: "download.audit.invalid", port: 443, network: "xhttp", security: "tls",
    sockopt: { domainStrategy: "AsIs" },
    tlsSettings: { alpn: ["h2"] }, xhttpSettings: {
        path: "/download", extra: { h2Params: download }
    }
};

for (let vnext in [false, true]) {
    incoming([node("proxy", {
        h2Params: { MaxReceiveBufferPerStream: "shadowed" }, extra: {
            H2PARAMS: upload, downloadSettings: split, headers: { "X-Audit": "control" }
        }
    }, {}, { domainStrategy: "AsIs" }, vnext)]);
    let profile = normalized();
    let outbound = profile.outbounds[0];
    let transport = outbound.transport;
    assert(length(profile.outbounds) == 1 && transport.h2_params.MaxReceiveBufferPerStream == 1048576 &&
        transport.h2_params.SendPingTimeout == 2000000000 && transport.h2_params.MaxEncoderHeaderTableSize == 4096 &&
        transport.h2_params.MaxConcurrentStreams == -1 && transport.h2_params.PermitProhibitedCipherSuites === true &&
        transport.h2_params.StrictMaxConcurrentRequests === true &&
        transport.headers["X-Audit"] == "control",
        "upload settings were dropped");
    assert(transport.download_settings.server == split.address &&
        transport.download_settings.transport.h2_params.MaxReceiveBufferPerStream == 32768 &&
        transport.download_settings.transport.h2_params.MaxReadFrameSize == 32768,
        "download settings were dropped or merged with upload");
    let restored = parser.parse_share_link(share_link.serialize_outbound_link(outbound));
    assert(restored?.transport?.h2_params?.MaxReceiveBufferPerStream == 1048576 &&
        restored?.transport?.download_settings?.transport?.h2_params?.MaxReadFrameSize == 32768,
        "share link lost HTTP/2 settings");
}

incoming([node("proxy", { h2Params: { maxreceivebufferperstream: 65536 } })]);
let initial = normalized();
assert(initial.outbounds[0].transport.h2_params.MaxReceiveBufferPerStream == 65536, "header field casing");
incoming([node("proxy", { h2Params: { MaxReceiveBufferPerStream: 65537 } })]);
assert(!parser.runtime_outbounds_values_equal(initial, normalized()), "single-field refresh was hidden");

for (let settings in [{ h2Params: {} }, { h2Params: { MaxReceiveBufferPerStream: 0,
    MaxConcurrentStreams: 0, StrictMaxConcurrentRequests: false } },
    { h2Params: { MaxReceiveBufferPerStream: "shadowed" }, extra: {} }]) {
    incoming([node("proxy", settings, { curvePreferences: [] })]);
    assert(normalized().outbounds[0].transport.h2_params == null, "default/hidden option was applied");
}

for (let invalid in [
    { MaxReceiveBufferPerStream: endpoint.address },
    { MaxReadFrameSize: 16383 },
    { MaxDecoderHeaderTableSize: -1 },
    { PingTimeout: 9223372036854775808 },
    { MaxConcurrentStreams: 2147483648 },
    { PermitProhibitedCipherSuites: "true" },
    { MaxEncoderHeaderTableSize: 1048577 },
    { MaxReceiveBufferPerStream: 32768, maxreceivebufferperstream: 16384 },
    { [account.id]: true },
    ["bad"]
]) {
    rejected([node("proxy", { h2Params: invalid })], "XHTTP h2Params");
}
rejected([node("proxy", {}, { curvePreferences: ["CurveP256"] })], "tlsSettings.curvePreferences");
rejected([node("proxy", {}, { fingerprint: "chrome", curvePreferences: ["CurveP256"] })], "requires fingerprint=unsafe");
rejected([node("proxy", {}, { fingerprint: "unsafe", curvePreferences: ["CurveP521"] })], "unsupported or duplicate group");
rejected([node("proxy", {}, { fingerprint: "unsafe", curvePreferences: "CurveP256, X25519" })],
    "unsupported or duplicate group");
rejected([node("proxy", {}, { fingerprint: "unsafe", curvePreferences: ["X25519MLKEM768"], maxVersion: "1.2" })],
    "unsupported TLS version");

incoming([node("curves", {}, { fingerprint: "UNSAFE", curvePreferences: "CurveP256,CurveP384,X25519,X25519MLKEM768",
    minVersion: "1.2", maxVersion: "1.3" })]);
let curves_profile = normalized();
let curves_tls = curves_profile.outbounds[0].tls;
assert(curves_tls.utls == null && curves_tls.min_version == "1.2" && curves_tls.max_version == "1.3" &&
    join(",", curves_tls.curve_preferences) == "p256,p384,x25519,x25519mlkem768",
    "unsafe TLS did not preserve the agreed curve subset");
assert(!share_link.serialize_outbound_link(curves_profile.outbounds[0]), "TLS curves lost to a generated link");
fs.writefile(work + "/extended-curves.json", sprintf("%J", curves_profile));

incoming([node("both", { downloadSettings: { ...split, tlsSettings: { fingerprint: "unsafe", curvePreferences: ["CurveP384"] } } },
    { fingerprint: "unsafe", curvePreferences: ["X25519"] })]);
let curve_split = normalized().outbounds[0];
assert(curve_split.tls.curve_preferences[0] == "x25519" &&
    curve_split.transport.download_settings.tls.curve_preferences[0] == "p384", "split TLS groups lost or mixed");

for (let strategy in ["UseIP", "ForceIP", "UseIPv4", "ForceIPv4", "UseIPv6", "ForceIPv6",
    "UseIPv4v6", "UseIPv6v4", "ForceIPv4v6", "ForceIPv6v4"]) {
    incoming([node("named", {}, {}, { domainStrategy: lc(strategy) })]);
    let profile = normalized();
    let outbound = profile.outbounds[0];
    assert(outbound.server == endpoint.address && outbound.xray_domain_strategy == strategy &&
        outbound.domain_strategy == null && outbound.domain_resolver == null, "named strategy was lost or changed");
    if (strategy == "ForceIPv4") {
        assert(!share_link.serialize_outbound_link(outbound), "named strategy lost to a generated link");
        fs.writefile(work + "/extended-domain.json", sprintf("%J", profile));
    }
}
let named_download = { ...split, xhttpSettings: { path: "/download" }, sockopt: { domainStrategy: "ForceIPv6" } };
for (let variant in [
    [{ domainStrategy: "ForceIPv4" }, "ForceIPv4", "ForceIPv6"],
    [{ domainStrategy: "ForceIPv4", penetrate: false }, "ForceIPv4", "ForceIPv6"],
    [{ domainStrategy: "ForceIPv4", penetrate: true }, "ForceIPv4", "ForceIPv4"],
    [{ penetrate: true }, null, null],
    [null, null, "ForceIPv6"]
]) {
    incoming([node("split-strategy", { downloadSettings: named_download }, {}, variant[0])]);
    let profile = normalized();
    let outbound = profile.outbounds[0];
    assert(outbound.xray_domain_strategy == variant[1] &&
        outbound.transport.download_settings.xray_domain_strategy == variant[2], "download sockopt policy lost or inherited incorrectly");
    if (variant[0] == null) {
        assert(!share_link.serialize_outbound_link(outbound), "download strategy lost to a generated link");
        fs.writefile(work + "/extended-download-domain.json", sprintf("%J", profile));
    }
}
rejected([node("split-strategy", { downloadSettings: { ...named_download, sockopt: { domainStrategy: "unknown" } } },
    {}, { domainStrategy: "ForceIPv4", penetrate: true })], "sockopt.domainStrategy");
rejected([node("split-strategy", { downloadSettings: named_download }, {},
    { domainStrategy: "ForceIPv4", penetrate: true, happyEyeballs: {} })], "sockopt.domainStrategy");
let mux_node = node("mux", {});
mux_node.settings.multiplex = { MAXINNERCONNS: 4, maxReuseTimes: 32, xudpMaxInnerConns: 8,
    xudpMaxReuseTimes: 64, xudpProxyUDP443: "skip" };
incoming([mux_node]);
let mux_profile = normalized();
let mux_outbound = mux_profile.outbounds[0];
assert(mux_outbound.xray_multiplex.maxInnerConns == 4 && mux_outbound.xray_multiplex.maxReuseTimes == 32 &&
    mux_outbound.xray_multiplex.xudpMaxInnerConns == 8 && mux_outbound.xray_multiplex.xudpMaxReuseTimes == 64 &&
    mux_outbound.xray_multiplex.xudpProxyUDP443 == "skip" && mux_outbound.multiplex == null &&
    mux_outbound.packet_encoding == null, "native Xray multiplex parameters were lost or changed");
assert(!share_link.serialize_outbound_link(mux_outbound), "multiplex lost to a generated link");
fs.writefile(work + "/extended-mux.json", sprintf("%J", mux_profile));

for (let invalid in [
    { maxInnerConns: -1 }, { maxInnerConns: 32768 }, { maxReuseTimes: 2147483648 },
    { xudpProxyUDP443: "direct" }, { maxInnerConns: "4" },
    { maxInnerConns: 2, MAXINNERCONNS: 4 }, { xudpmultiplex: 4 }
])
    rejected([{ ...mux_node, settings: { ...mux_node.settings, multiplex: invalid } }], "settings.multiplex");
let vision_node = { ...mux_node, settings: { ...mux_node.settings, flow: "xtls-rprx-vision" },
    streamSettings: { security: "tls", network: "raw" } };
rejected([vision_node], "TCP pool is incompatible with Vision");
vision_node.settings.multiplex = { xudpMaxInnerConns: 8 };
incoming([vision_node]);
assert(normalized().outbounds[0].xray_multiplex.xudpMaxInnerConns == 8, "Vision XUDP pool lost");
let legacy_mux = node("legacy", {}, {}, {}, true);
legacy_mux.settings.multiplex = { maxInnerConns: 2 };
rejected([legacy_mux], "settings.multiplex requires flat settings");
legacy_mux.settings.multiplex = { maxInnerConns: 0, xudpMaxInnerConns: 0, maxReuseTimes: 32 };
incoming([legacy_mux]);
assert(normalized().outbounds[0].xray_multiplex == null, "disabled legacy Xray mux leaked into the core");

let native_base = { type: "vless", tag: "invalidated", server: endpoint.address, server_port: endpoint.port,
    uuid: account.id, tls: { enabled: true } };
for (let invalid in [
    ["curve-p521", { ...native_base, tls: { enabled: true, curve_preferences: ["p521"] } }],
    ["curve-bad", { ...native_base, tls: { enabled: true, curve_preferences: "bad" } }],
    ["curve-hybrid", { ...native_base, tls: { enabled: true, curve_preferences: ["x25519mlkem768"], max_version: "1.2" } }],
    ["download-p521", { ...native_base, transport: { type: "xhttp", download_settings: {
        server: split.address, server_port: split.port, transport: { type: "xhttp" },
        tls: { enabled: true, curve_preferences: ["p521"] }
    } } }],
    ["download-bad", { ...native_base, transport: { type: "xhttp", download_settings: {
        server: split.address, server_port: split.port, transport: { type: "xhttp" },
        tls: { enabled: true, curve_preferences: ["bad"] }
    } } }],
    ["download-hybrid", { ...native_base, transport: { type: "xhttp", download_settings: {
        server: split.address, server_port: split.port, transport: { type: "xhttp" },
        tls: { enabled: true, curve_preferences: ["x25519mlkem768"], max_version: "1.2" }
    } } }],
    ["mux-native", { ...native_base, xray_multiplex: { maxInnerConns: 2 }, multiplex: { enabled: true } }],
    ["mux-range", { ...native_base, xray_multiplex: { xudpMaxReuseTimes: -1 } }],
    ["mux-encoding", { ...native_base, xray_multiplex: { xudpMaxInnerConns: 2 }, packet_encoding: "packetaddr" }],
    ["domain-invalid", { ...native_base, xray_domain_strategy: "unknown" }],
    ["domain-conflict", { ...native_base, xray_domain_strategy: "ForceIPv4",
        domain_resolver: { server: "dns", strategy: "ipv6_only" } }],
    ["domain-bind", { ...native_base, xray_domain_strategy: "UseIP", inet4_bind_address: "127.0.0.1" }],
    ["download-domain", { ...native_base, transport: { type: "xhttp", download_settings: {
        server: split.address, server_port: split.port, transport: { type: "xhttp" },
        xray_domain_strategy: "prefer_ipv6"
    } } }],
    ["download-domain-conflict", { ...native_base, domain_strategy: "ipv4_only",
        transport: { type: "xhttp", download_settings: { server: split.address, server_port: split.port,
            transport: { type: "xhttp" }, xray_domain_strategy: "ForceIPv6"
    } } }]
])
    fs.writefile(work + "/rejected-" + invalid[0] + ".json", sprintf("%J", { outbounds: [invalid[1]] }));
function literal_vless(address, strategy, extra_sockopt, proxy_settings) {
    return { tag: "literal", protocol: "vless", proxySettings: proxy_settings,
        settings: { ...endpoint, ...account, address }, streamSettings: { network: "raw", security: "tls",
            sockopt: { domainStrategy: strategy, ...(extra_sockopt || {}) } } };
}
for (let variant in [
    ["192.0.2.1", "ForceIPv4", "ipv4_only"],
    ["2001:db8::1", "ForceIPv6", "ipv6_only"]
]) {
    incoming([literal_vless(variant[0], variant[1])]);
    let profile = normalized();
    let outbound = profile.outbounds[0];
    assert(outbound.server == variant[0] && outbound.domain_strategy == variant[2] &&
        outbound.transport == null && outbound.domain_resolver == null, "literal strategy changed the endpoint or DNS");
    fs.writefile(work + "/literal-" + variant[2] + ".json", sprintf("%J", profile));
}
rejected([literal_vless(endpoint.address, "UseIP", { happyEyeballs: {} })], "sockopt.domainStrategy");
for (let address in [
    "2001:db8:ffff::1", "2001:db8::ffff", "::ffff", "::ffff:0",
    "2001:db8:0:0:0:ffff:0:1", "2001:db8::192.0.2.1"
]) {
    incoming([literal_vless(address, "ForceIPv6")]);
    let outbound = normalized().outbounds[0];
    assert(outbound.server == address && outbound.domain_strategy == "ipv6_only",
        "ordinary IPv6 was mistaken for IPv4-mapped IPv6");
}
for (let address in [
    "::ffff:c000:201", "0:0::0:ffff:c000:201", "0:0000:0:0:0:FFFF:c000:201",
    "0:0:0:0:0:ffff::", "0:0:0:0:0:ffff:abcd::", "::ffff:192.0.2.1",
    "0:0:0:0:0:FFFF:192.0.2.1", "2001:db8::192.00.2.1"
])
    rejected([literal_vless(address, "ForceIPv6")], "sockopt.domainStrategy");
rejected([literal_vless("192.0.2.1", "ForceIPv6")], "sockopt.domainStrategy");
rejected([literal_vless("192.0.2.1", "ForceIPv4", { addressPortStrategy: "SrvAddressOnly" })],
    "sockopt.domainStrategy");
rejected([literal_vless("192.0.2.1", "ForceIPv4", null, { tag: "other" })], "sockopt.domainStrategy");
let socks = { protocol: "socks", tag: "socks-via-vless", settings: endpoint,
    streamSettings: { sockopt: { dialerProxy: "proxy", domainStrategy: "ForceIPv4" } } };
incoming([{ ...socks, streamSettings: { sockopt: { domainStrategy: "UseIPv6" } } }]);
assert(normalized().outbounds[0].xray_domain_strategy == "UseIPv6", "plain SOCKS lost its named strategy");
let hy2 = { protocol: "hysteria", tag: "hy2", settings: { ...endpoint, version: 2, password: account.id },
    streamSettings: { network: "hysteria", security: "tls" } };
rejected([node("proxy", {}), socks], "sockopt.domainStrategy");
rejected([node("proxy", {}), { ...hy2, streamSettings: {
    ...hy2.streamSettings, sockopt: { domainStrategy: "ForceIPv4" }
} }], "sockopt.domainStrategy");
rejected([node("proxy", {}), { ...hy2, streamSettings: {
    ...hy2.streamSettings, tlsSettings: { curvePreferences: ["CurveP256"] }
} }], "tlsSettings.curvePreferences");
rejected([node("proxy", { downloadSettings: { ...split,
    xhttpSettings: { h2Params: { MaxReceiveBufferPerStream: "bad" } }
} })], "XHTTP h2Params");
incoming([node("proxy", { downloadSettings: { ...split, sockopt: { domainStrategy: "" } } })]);
assert(normalized().outbounds[0].transport.download_settings.server == split.address, "neutral download strategy rejected");
rejected([node("proxy", {}), node("split", { downloadSettings: { ...split,
    sockopt: { domainStrategy: "AsIs", dialerProxy: "proxy" }
} })], "unsupported XHTTP downloadSettings.sockopt");
rejected([node("proxy", { downloadSettings: { xhttpSettings: { h2Params: download } } })],
    "requires a separate download endpoint");
rejected([node("pool-a", {}), node("pool-b", { h2Params: { StrictMaxConcurrentRequests: "bad" } }),
    { protocol: "freedom", tag: "direct" }], "XHTTP h2Params", {
    balancers: [{ tag: "pool", selector: ["pool-"], fallbackTag: "direct" }],
    rules: [{ type: "field", balancerTag: "pool" }]
});

let link = "vless://" + account.id + "@" + endpoint.address + ":443?security=tls&type=xhttp";
let bad_link = link + "&extra=%7B%22h2Params%22%3A%7B%22MaxReadFrameSize%22%3A123%7D%7D";
for (let raw in [link + "#good\n" + bad_link + "#bad", b64enc(link + "#good\n" + bad_link + "#bad")]) {
    let before = fs.readfile(output);
    fs.writefile(input, raw);
    let error = "";
    assert(!parser.normalize_content_value(input, output, message => { error = message; }) &&
        index(error, "MaxReadFrameSize is out of range") >= 0, "malformed h2 query escaped validation");
    assert(fs.readfile(output) === before && length(fs.glob(output + ".forkop.*")) == 0,
        "malformed h2 query left a partial update");
}

incoming([node("proxy", { h2Params: upload, downloadSettings: split })]);
let active = normalized();
let active_text = fs.readfile(output);
let old_link = share_link.serialize_outbound_link(active.outbounds[0]);
fs.writefile(input, old_link);
let uri_cache = normalized();
let uri_node = uri_cache.outbounds[0];
assert(uri_cache.format == "uri-list" && uri_node.share_link == old_link, "missing local URI cache provenance");
delete uri_node.transport.h2_params;
delete uri_node.transport.download_settings.transport.h2_params;
let uri_legacy_text = sprintf("%J", uri_cache);
fs.writefile(work + "/uri-legacy-cache.json", uri_legacy_text);
let repaired = parser.repair_cached_outbounds(uri_cache.outbounds, uri_cache.format)[0].transport;
assert(repaired.h2_params.MaxReceiveBufferPerStream == 1048576 &&
    repaired.download_settings.transport.h2_params.MaxReceiveBufferPerStream == 32768,
    "old URI cache did not recover separate HTTP/2 settings");

let override = json(uri_legacy_text).outbounds[0];
override.transport.h2_params = { MaxReceiveBufferPerStream: 131072 };
override.transport.download_settings.transport.h2_params = { PingTimeout: 0 };
for (let repair_pass in [1, 2]) {
    parser.repair_cached_outbounds([override], "uri-list");
    assert(override.transport.h2_params.MaxReceiveBufferPerStream == 131072 &&
        override.transport.download_settings.transport.h2_params.PingTimeout == 0 &&
        !exists(override.transport.download_settings.transport.h2_params, "MaxReadFrameSize"),
        "cached values lost on repair pass " + repair_pass);
}
let changed_address = json(uri_legacy_text).outbounds[0];
changed_address.transport.download_settings.server = "other.audit.invalid";
parser.repair_cached_outbounds([changed_address], "uri-list");
assert(!exists(changed_address.transport.download_settings.transport, "h2_params"), "changed endpoint inherited H2");
let native_with_link = json(uri_legacy_text).outbounds[0];
delete native_with_link.transport.download_settings;
parser.repair_cached_outbounds([native_with_link], "sing-box-json");
assert(!exists(native_with_link.transport, "h2_params") &&
    !exists(native_with_link.transport.download_settings.transport, "h2_params"),
    "untrusted native share link injected H2 settings");

let native_transport = active.outbounds[0].transport;
for (let variant in [[null, { StrictMaxConcurrentRequests: false }], [{ PingTimeout: 0 }, null],
    [{}, { MaxConcurrentStreams: 0 }]]) {
    native_transport.h2_params = variant[0];
    native_transport.download_settings.transport.h2_params = variant[1];
    let text = sprintf("%J", active);
    fs.writefile(input, text);
    let native = normalized().outbounds[0].transport;
    assert(!exists(native, "h2_params") && !exists(native.download_settings.transport, "h2_params"),
        "neutral native defaults reached the core");
    fs.writefile(work + "/native-old-cache.json", text);
}
native_transport.h2_params = { maxreceivebufferperstream: 65536, PingTimeout: 0 };
fs.writefile(input, sprintf("%J", active));
let native = normalized().outbounds[0].transport;
assert(native.h2_params.MaxReceiveBufferPerStream == 65536 && length(keys(native.h2_params)) == 1,
    "native active parameter lost or not canonicalized");
fs.writefile(output, active_text);
incoming([node("proxy", { h2Params: upload, downloadSettings: split })]);
print("XHTTP h2Params import, precedence, split, share links and refusal passed\n");

let vision_input = work + "/vision-feed";
let vision_output = work + "/vision-normalized.json";
let ordinary_vision = "xtls-rprx-vision";
let udp443_vision = "xtls-rprx-vision-udp443";
let vision_uri = "vless://" + account.id + "@" + endpoint.address + ":443?security=tls&type=tcp&flow=";
let native_vision = {
    type: "vless", tag: "udp443", server: endpoint.address, server_port: endpoint.port,
    uuid: account.id, flow: udp443_vision, tls: { enabled: true }
};
let vision_stream = { security: "tls", network: "raw" };
let flat_vision = { protocol: "vless", tag: "udp443", streamSettings: vision_stream,
    settings: { ...endpoint, ...account, flow: udp443_vision } };
let legacy_vision = { ...flat_vision, settings: {
    vnext: [{ ...endpoint, users: [{ ...account, flow: udp443_vision }] }]
} };
for (let raw in [
    vision_uri + udp443_vision + "#udp443", sprintf("%J", { outbounds: [native_vision] }),
    sprintf("%J", { outbounds: [flat_vision] }), sprintf("%J", { outbounds: [legacy_vision] })
]) {
    fs.writefile(vision_input, raw);
    let payload = parser.normalize_content_value(vision_input, vision_output);
    assert(length(payload?.outbounds) == 1 && payload.outbounds[0].flow == udp443_vision,
        "explicit Vision UDP/443 was lost in subscription import");
    let share = share_link.serialize_outbound_link(payload.outbounds[0]);
    assert(parser.parse_share_link(share)?.flow == udp443_vision, "explicit Vision UDP/443 was lost in share link");
}
fs.writefile(vision_input, vision_uri + ordinary_vision + "#ordinary\n" + vision_uri + udp443_vision + "#udp443");
let mixed_vision = parser.normalize_content_value(vision_input, vision_output);
assert(length(mixed_vision?.outbounds) == 2 && mixed_vision.outbounds[0].flow == ordinary_vision &&
    mixed_vision.outbounds[1].flow == udp443_vision, "ordinary and UDP/443 Vision flows were mixed");
