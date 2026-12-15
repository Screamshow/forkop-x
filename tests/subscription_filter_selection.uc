#!/usr/bin/env ucode
// Run with FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR, TMP_SUBSCRIPTION_FOLDER,
// FORKOP_UCI_STATE_FILE pointing at an isolated test directory.
let fs = require("fs");
let common = require("core.common");
let selection = require("subscription.filter_selection");
let uci = require("core.uci");
let connections = require("config.connections");
let checks = 0;
function expect(value, message) {
    if (!value) die("FAIL: " + message + "\n");
    checks++;
}
function eq(actual, expected, message) {
    expect(sprintf("%J", actual) == sprintf("%J", expected), message);
}
let old = [ { name: "Moscow #1", key: "removed" }, { name: "Moscow #2", key: "keep" } ];
let next = [ { name: "Moscow #1", key: "keep" } ];
let r = selection.reconcile([ "Moscow #2" ], [], old, next);
eq(r.names, [ "Moscow #1" ], "renumber selected second server");
eq(r.records[0].keys, [ "keep" ], "preserve selected identity");
r = selection.reconcile([ "Moscow #1" ], [], old, next);
eq(r.records[0].keys, [ "removed" ], "deleted server keeps tombstone");
r = selection.reconcile([ "Moscow #1" ], r.records, next, next);
eq(r.records[0].keys, [ "removed" ], "repeated refresh must not rebind deleted server");
let swapped = [ { name: "Moscow #2", key: "removed" }, { name: "Moscow #1", key: "keep" } ];
r = selection.reconcile([ "Moscow #1", "Moscow #2" ], [], old, swapped);
eq(r.names, [ "Moscow #2", "Moscow #1" ], "simultaneous swaps do not cascade");
eq(r.records[0].keys, [ "removed" ], "first swapped identity");
let duplicates = [ { name: "Same", key: "source-a" }, { name: "Same", key: "source-b" } ];
r = selection.reconcile([ "Same" ], [], duplicates,
    [ { name: "A", key: "source-a" }, { name: "B", key: "source-b" } ]);
eq(r.names, [ "A", "B" ], "duplicate names keep both selected connections");
eq(r.records[0].keys, [ "source-a" ], "split names receive their own identity");
eq(r.records[1].keys, [ "source-b" ], "split selection remains independently editable");
r = selection.reconcile([ "Same" ], [], duplicates,
    [ { name: "B", key: "source-b" }, { name: "A", key: "source-a" } ]);
eq(r.names, [ "B", "A" ], "resolved names retain their order in the new feed");
r = selection.reconcile([ "Explicit new choice" ], [ { name: "Old", keys: [ "old" ] } ],
    [ { name: "Explicit new choice", key: "new" } ], [ { name: "Renamed", key: "new" } ]);
eq(r.names, [ "Renamed" ], "user selection overrides previous binding");
let a = { tag: "Old", remark: "Old", type: "vless", server: "example.test", server_port: 443, uuid: "test-user" };
let b = { ...a, tag: "New", remark: "New", __forkop_filter_names: [ "Old" ] };
expect(selection.connection("source-a", a) == selection.connection("source-a", b), "connection identity ignores names");
expect(selection.connection("source-a", a) != selection.connection("source-b", a), "source identities remain distinct");
let staged = { include: [{ name: "B", keys: ["selected"] }], _include_values: ["B"],
    _include_previous: { values: ["A"], records: [{ name: "A", keys: ["selected"] }] } };
eq(selection.bound_names(staged, "include", ["A"]), { A: ["selected"] }, "interrupted commit keeps old filter bound");
eq(selection.bound_names(staged, "include", ["B"]), { B: ["selected"] }, "committed filter uses new binding");
eq(selection.bound_names(staged, "include", ["Explicit new choice"]), {}, "user edit does not inherit stale bindings");

let dir = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR");
let runtime = getenv("TMP_SUBSCRIPTION_FOLDER");
expect(dir && runtime && getenv("FORKOP_UCI_STATE_FILE"), "isolated paths required");
fs.mkdir(dir, 0700); fs.mkdir(runtime, 0700);
uci.set_section("forkop.test", "section");
uci.set("forkop.test.connection_type", "subscription");
uci.set_section("forkop.group", "urltest");
uci.set("forkop.group.section", "test");
uci.set("forkop.group.include_outbounds", "Moscow #2");
connections.set_item_sections_from_data({ urltest: [ { ".name": "group", ".type": "urltest", section: "test", include_outbounds: [ "Moscow #2" ] } ] });
let section = { ".name": "test", subscription_url: "https://subscription.test/feed" };
let identity = require("subscription.filter_identity");
let selected = selection.selected_aliases(section, section.subscription_url);
expect(selected["Moscow #2"], "explicit name protected");
let feed = { outbounds: [{ ...a, tag: "Moscow #2", remark: "Moscow #2" }] };
for (let i = 0; i < 100; i++)
    feed = identity.inherit_names(feed, { outbounds: [
        { ...a, tag: "rename-" + i, remark: "rename-" + i, __forkop_filter_names: ["untrusted"] }
    ] }, selected);
let history = feed.outbounds[0].__forkop_filter_names;
expect(length(history) == 17 && history[0] == "rename-98" &&
    index(history, "Moscow #2") >= 0 && index(history, "untrusted") < 0,
    "rename history bounded and explicit filter preserved");
// Use the same descriptor path as a real URLTest, with synthetic feed snapshots.
let before = { section, previous: old, saved: {}, descriptors: [ {
    key: selection.urltest_key(section, "group"), side: "include", values: [ "Moscow #2" ],
    owner: "group", field: "include_outbounds", nested: "" } ] };
// No configured feed is required for this UCI/private-state test: the selected
// host is absent and must be persisted as a tombstone without exposing its key.
let result = selection.finish(before);
expect(result.ok, "persist bindings");
let saved = selection.read("test");
eq(saved[selection.urltest_key(section, "group")].include[0].keys, [ "keep" ], "persisted identity");
expect((fs.stat(dir + "/test.filter-bindings").mode & 0777) == 0600, "binding cache private");
expect(index(fs.readfile(getenv("FORKOP_UCI_STATE_FILE")), "keep") < 0, "private identity not written to UCI");

// Real cache -> UCI migration, followed by a second update. Persisted bindings
// must use the renamed value, with no stale alias capable of changing choices.
let old_node = { ...a, tag: "Moscow #2", remark: "Moscow #2" };
let new_node = { ...a, tag: "Moscow #1", remark: "Moscow #1" };
let source = "https://subscription.test/feed";
connections.set_item_sections_from_data({
    subscription_url: [ { ".name": "source", section: "test", url: source } ],
    urltest: [ { ".name": "group", section: "test", include_outbounds: [ "Moscow #2" ] } ]
});
fs.unlink(dir + "/test.filter-bindings");
common.write_private_json_file(runtime + "/test-subscription-1.json", { outbounds: [ old_node ] });
before = selection.snapshot(section);
expect(length(before.previous) == 1, "snapshot reads configured source");
common.write_private_json_file(runtime + "/test-subscription-1.json", { outbounds: [ new_node ] });
let journal = runtime + "/.update-rollback";
result = selection.finish(before, journal);
expect(result.ok && result.changed, "guarded rename updates UCI");
expect((fs.stat(journal + "/test.filters").mode & 0777) == 0600, "private filter journal");
expect(selection.rollback(journal) && selection.rollback(journal), "retry failed rename rollback");
eq(uci.get_all("forkop", "group").include_outbounds, "Moscow #2", "restored previous filter");
expect(fs.stat(dir + "/test.filter-bindings") == null, "removed provisional bindings");
fs.unlink(journal + "/test.filters");
expect(selection.finish(before, journal).ok, "repeat guarded migration");
uci.set("forkop.group.include_outbounds", "Manual");
expect(selection.rollback(journal), "manual edit rollback");
eq(uci.get_all("forkop", "group").include_outbounds, "Manual", "concurrent edit wins");
uci.set("forkop.group.include_outbounds", "Moscow #2");
fs.unlink(journal + "/test.filters");
result = selection.finish(before);
expect(result.ok && result.changed, "cache rename updates UCI");
eq(uci.get_all("forkop", "group").include_outbounds, "Moscow #1", "UCI displays current name");
saved = selection.read("test");
eq(map(saved[selection.urltest_key(section, "group")].include, record => record.name), [ "Moscow #1" ], "obsolete binding names removed after commit");

connections.set_item_sections_from_data({
    subscription_url: [ { ".name": "source", section: "test", url: source } ],
    urltest: [ { ".name": "group", section: "test", include_outbounds: [ "Moscow #1" ] } ]
});
before = selection.snapshot(section);
let addressed = { ...new_node, server: "192.0.2.10" };
common.write_private_json_file(runtime + "/test-subscription-1.json", { outbounds: [ addressed ] });
let original = fs.readfile(dir + "/test.filter-bindings");
result = selection.finish(before, journal);
expect(result.ok && !result.changed, "binding-only update");
expect(selection.rollback(journal), "binding-only rollback");
eq(fs.readfile(dir + "/test.filter-bindings"), original, "restored prior sidecar exactly");
fs.unlink(journal + "/test.filters");
result = selection.finish(before);
expect(result.ok, "domain to IP refresh succeeds");
saved = selection.read("test");
eq(saved[selection.urltest_key(section, "group")].include[0].keys,
    [ selection.connection(source, addressed) ], "domain to IP updates persisted binding");
before = selection.snapshot(section);
result = selection.finish(before);
expect(result.ok, "repeated address refresh succeeds");
let replacement = { ...new_node, server: "replacement.test", uuid: "different-user" };
common.write_private_json_file(runtime + "/test-subscription-1.json", { outbounds: [ replacement ] });
result = selection.finish(before);
expect(result.ok, "removed pinned connection can be persisted");
saved = selection.read("test");
expect(index(saved[selection.urltest_key(section, "group")].include[0].keys,
    selection.connection(source, replacement)) < 0, "reused name never rebinds after removal");

function candidate(node, src) {
    return { name: node.tag, key: selection.connection(src || source, node) };
}

let repaired_auth = { type: "trojan", tag: "Repaired", server: "127.0.0.1", server_port: 443,
    password: "qa+one", share_link: "trojan://qa+one@127.0.0.1:443#Repaired" };
let previous_auth = { ...repaired_auth, password: "qa one" };
let before_key = selection.connection(source, previous_auth);
let after_key = selection.connection(source, repaired_auth);
let repaired_candidate = { ...candidate(repaired_auth), previous_keys: selection.previous_connections(source, repaired_auth) };
eq(repaired_candidate.previous_keys, [before_key], "recognize the old decoding of the same share link");
eq(selection.migrate_identity_keys([before_key], [repaired_candidate]), [after_key], "migrate a unique repaired password");
eq(selection.migrate_identity_keys([before_key], [repaired_candidate, candidate(previous_auth)]), [before_key],
    "preserve an exact match if the provider also has a separate node with the old password");
eq(selection.migrate_identity_keys([before_key], [repaired_candidate, { ...repaired_candidate, key: "ambiguous" }]), [before_key],
    "avoid migrating an ambiguous repair");
eq(selection.reconcile(["Repaired"], [{name:"Repaired", keys:[before_key]}], [], [repaired_candidate]).records[0].keys,
    [after_key], "persist repaired URLTest selection on the next reconciliation");

let parser = require("subscription.parser");
for (let scheme in ["WS", "splithttp"]) {
    let link = "vless://test@127.0.0.1:443?type=" + scheme + "&path=%2Fa#New";
    let node = parser.parse_share_link(link);
    let old = { ...node, tag: "Old" };
    delete old.transport;
    let old_key = selection.connection(source, old);
    let fresh = { ...candidate(node), previous_keys: selection.previous_connections(source, node) };
    eq(fresh.previous_keys, null, "new transport cannot claim TCP binding");
    eq(selection.reconcile(["Old"], [{name:"Old",keys:[old_key]}], [candidate(old)], [fresh]).records[0].keys,
        [old_key], "genuine TCP deletion preserves tombstone");
    node = { ...old, tag:"New" };
    parser.repair_cached_outbounds([node], "uri-list");
    let current = { ...candidate(node), previous_keys: selection.previous_connections(source, node) };
    eq(current.key, fresh.key, "repair evidence is not part of connection identity");
    eq(selection.reconcile(["Old"], [{name:"Old",keys:[old_key]}], [current], [fresh]).records[0].keys,
        [fresh.key], "carry verified cache repair into fresh feed");
    let forged = { ...node };
    parser.repair_cached_outbounds([forged], "sing-box-json");
    eq(selection.previous_connections(source, forged), null, "structured feed cannot forge repair");
    eq(current.previous_keys, [old_key], "repair only old URI alias " + scheme);
    eq(selection.migrate_identity_bindings({Old:[old_key]}, [current]), {Old:[current.key]}, "generator migrates saved bindings");
    eq(selection.reconcile(["Old"], [{name:"Old",keys:[old_key]}], [], [current]).names, ["New"], "renamed repaired identity");
    eq(selection.migrate_identity_keys([old_key], [current, candidate(old)]), [old_key], "exact TCP still wins");
    eq(selection.migrate_identity_keys([old_key], [current, {...current,key:"other"}]), [old_key], "ambiguous URI not rebound");
    eq(selection.previous_connections(source, {...node,share_link:replace(link,scheme,node.transport.type)}), null, "canonical URI was not broken");
    eq(selection.previous_connections(source, {...node,transport:{...node.transport,path:"/other"}}), null, "different transport must not migrate");
}
let old_trojan = { ...previous_auth, share_link:"trojan://qa+one@127.0.0.1:443?type=WS#Repaired", tls:{enabled:true} };
let old_trojan_key = selection.connection(source, old_trojan);
parser.repair_cached_outbounds([old_trojan], "uri-list");
expect(old_trojan.password == "qa+one" && old_trojan.transport?.type == "ws", "both repairs in one pass");
expect(index(selection.previous_connections(source, old_trojan), old_trojan_key) >= 0, "combined legacy password and transport key");

let original = candidate(new_node);
let moved = candidate(addressed);
function migration(next, previous) {
    return selection.reconcile([new_node.tag], [{name:new_node.tag,keys:[original.key]}],
        previous || [original], next).records[0].keys;
}
eq(migration([moved]), [moved.key], "unique address change accepted");
eq(migration([moved], []), [moved.key], "saved old binding repairs already refreshed cache");
eq(migration([moved], [moved]), [moved.key], "recovery uses updated cache with stale saved binding");
eq(migration([candidate({...addressed, server:'192.0.2.11'}), moved]),
    [original.key], "duplicate names do not migrate");
eq(migration([candidate(addressed, 'different-source')]), [original.key], "source change rejected");
eq(migration([candidate({...addressed, server_port:8443})]), [original.key], "port change rejected");
eq(migration([candidate({...addressed, tls:{enabled:true}})]), [original.key], "TLS change rejected");
eq(migration([candidate({...addressed, transport:{type:'ws'}})]), [original.key], "transport change rejected");
eq(migration([moved, candidate({...new_node,tag:'Renamed'})]),
    [original.key], "surviving renamed identity wins over reused name");
eq(migration([moved], [original,moved]), [original.key], "existing different node cannot take over name");
let reverse = selection.reconcile([addressed.tag], [{name:addressed.tag,keys:[moved.key]}],
    [moved], [original]);
eq(reverse.records[0].keys, [original.key], "IP to domain change accepted");

let fixture = { settings: { ".name": "settings", ".type": "settings" },
    section: [{ ".name": "test", ".type": "section", enabled: "1", action: "connection", subscription_urls: [ source ] }],
    urltest: [{ ".name": "group", ".type": "urltest", section: "test", name: "Pinned", filter_mode: "include", include_outbounds: [ "Moscow #1" ] }] };
// Run the generator against the pre-upgrade cache and private filter records.
let alias_node = parser.parse_share_link("vless://test@127.0.0.1:443?type=WS&path=%2Fa#Alias");
delete alias_node.transport;
let alias_key = selection.connection(source, alias_node);
push(fixture.section, { ...fixture.section[0], ".name": "aliases" });
push(fixture.urltest, { ...fixture.urltest[0], ".name": "inc", section:"aliases", include_outbounds:["Alias"] });
push(fixture.urltest, { ...fixture.urltest[0], ".name": "exc", section:"aliases", name:"Excluded", filter_mode:"exclude",
    include_outbounds:[], exclude_outbounds:["Alias"] });
common.write_private_json_file(dir + "/aliases.filter-bindings", {
    "urltest:aliases:inc": { include:[{name:"Alias",keys:[alias_key]}] },
    "urltest:aliases:exc": { exclude:[{name:"Alias",keys:[alias_key]}] }
});
common.write_private_json_file(runtime + "/aliases-subscription-1.json", { format:"uri-list", outbounds: [ alias_node, a ] });
fs.writefile(runtime + "/aliases-subscription-1.url", source + "\n");
fs.writefile(runtime + "/aliases-subscription-1.user_agent", "INCY/" + require("core.constants").FORKOP_VERSION + "\n");
common.write_private_json_file(runtime + "/fixture.json", fixture);
common.write_private_json_file(runtime + "/test-subscription-1.json", { outbounds: [ replacement, { ...old_node, server: addressed.server } ] });
fs.writefile(runtime + "/test-subscription-1.url", source + "\n");
fs.writefile(runtime + "/test-subscription-1.user_agent", "INCY/" + require("core.constants").FORKOP_VERSION + "\n");

let legacy_settings = sprintf("%J", { urltest: { urltest_include_outbounds: [ "Moscow #2" ], urltest_exclude_outbounds: [ "Moscow #2" ] } });
let legacy_section = { ".name": "legacy", urltest_enabled: "1", urltest_settings: legacy_settings };
uci.set_section("forkop.legacy", "section");
uci.set("forkop.legacy.urltest_settings", legacy_settings);
connections.set_item_sections_from_data({ subscription_url: [{ ".name": "legacy_source", section: "legacy", url: source }] });
common.write_private_json_file(runtime + "/legacy-subscription-1.json", { outbounds: [ old_node ] });
before = selection.snapshot(legacy_section);
common.write_private_json_file(runtime + "/legacy-subscription-1.json", { outbounds: [ new_node ] });
result = selection.finish(before);
expect(result.ok && result.changed, "legacy nested filters migrated");
let migrated = json(uci.get("forkop.legacy.urltest_settings"));
eq(migrated.urltest.urltest_include_outbounds, [ "Moscow #1" ], "legacy include updated");
eq(migrated.urltest.urltest_exclude_outbounds, [ "Moscow #1" ], "legacy exclude updated without overwriting include");

uci.set_section("forkop.priority", "section");
uci.set_section("forkop.pg", "priority_group");
uci.set("forkop.pg.section", "priority");
uci.set_section("forkop.level", "priority_level");
uci.set("forkop.level.group", "pg");
uci.set("forkop.level.server_name", "Moscow #2");
connections.set_item_sections_from_data({
    subscription_url: [{ ".name": "priority_source", section: "priority", url: source }],
    priority_group: [{ ".name": "pg", section: "priority" }],
    priority_level: [{ ".name": "level", group: "pg", server_name: [ "Moscow #2" ] }]
});
common.write_private_json_file(runtime + "/priority-subscription-1.json", { outbounds: [ old_node ] });
before = selection.snapshot({ ".name": "priority" });
common.write_private_json_file(runtime + "/priority-subscription-1.json", { outbounds: [ new_node ] });
result = selection.finish(before, journal);
expect(result.ok && result.changed, "priority filter migrated");
uci.set("forkop.level.group", "different");
expect(selection.rollback(journal), "reparented level rollback");
eq(uci.get("forkop.level.server_name"), "Moscow #1", "priority legacy server_name updated");
printf("PASS: subscription filter selection (%d checks)\n", checks);
