#!/usr/bin/env ucode
let fs = require("fs");
let identity = require("xrust.cache_identity");
let work = ARGV[0];
let lib = ARGV[1];
function expect(value, message) {
    if (!value) { warn("FAIL: ", message, "\n"); exit(1); }
}
function quote(value) { return "'" + replace(value, /'/g, "'\\''") + "'"; }
let base = work + "/custom.db";
let fixture = work + "/fixture.json";
let runtime = work + "/runtime-cache.json";
let uci_state = work + "/uci-cache-state";
fs.writefile(runtime, sprintf("%J", { experimental: { cache_file: { enabled: true, path: base } } }));
fs.writefile(uci_state, "forkop.settings.config_path=" + runtime + "\n");
let probe = fs.popen("env FORKOP_UCI_STATE_FILE=" + quote(uci_state) + " ucode -L " + quote(lib) + " " +
    quote(lib + "/components/action.uc") + " runtime-cache-path-fixture", "r");
let runtime_path = trim(probe.read("all"));
expect(probe.close() == 0 && runtime_path == base, "component action reads runtime cache path (forward reference regression)");
fs.writefile(fixture, sprintf("%J", {
    settings: { ".name": "settings", ".type": "settings", dns_server: "1.1.1.1", cache_path: base },
    section: [{ ".name": "probe", ".type": "section", enabled: "1", action: "connection",
        outbound_jsons: [ '{"type":"direct"}' ] }]
}));
// Native Xrust always uses the same store as the legacy Rust X backend.
// Stores from other core families must remain untouched.
let expected = base + ".forkop-rust-x";
let stores = [
    { path: base, content: "legacy upstream cache" },
    { path: base + ".forkop-x", content: "legacy Sing-Box X cache" },
    { path: base + ".forkop-extended", content: "legacy Extended cache" },
    { path: expected, content: "legacy Rust X mapping" }
];
for (let store in stores)
    fs.writefile(store.path, store.content);
expect(identity.path(base) == expected, "native Xrust keeps the historical cache suffix");

for (let version in ["0.0.44", "0.0.73", "0.0.44"]) {
    let output = work + "/config.json";
    let args = ["ucode", "-L", lib, lib + "/xrust/generator.uc", "generate-config-fixture",
        fixture, output, "127.0.0.1", "0", "1", "", version];
    let command = [];
    for (let arg in args) push(command, quote(arg));
    expect(system(join(" ", command)) == 0, "generate " + version);
    let cache = json(fs.readfile(output)).experimental.cache_file;
    expect(cache.path == expected && cache.enabled && cache.store_fakeip,
        "generated cache identity " + version);
    for (let store in stores)
        expect(fs.readfile(store.path) == store.content, "generator modified cache file " + store.path);
}
print("PASS: native Xrust custom cache path, family isolation and update/rollback compatibility\n");
