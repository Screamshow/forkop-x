#!/usr/bin/env ucode

let fs = require("fs");
let common = require("core.common");
let identity = require("subscription.filter_identity");
let parser = require("subscription.parser");
let uci = require("core.uci");
let connections = require("config.connections");
const CONFIG = getenv("FORKOP_CONFIG_NAME") || "forkop";
const CACHE = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR") || "/etc/forkop/subscription-cache";
const RUNTIME = getenv("TMP_SUBSCRIPTION_FOLDER") || "/tmp/xrust/subscriptions";

function list(value) {
    return type(value) == "array" ? value : value == null || value == "" ? [] : [ value ];
}

// Private cache only: connection keys contain credentials and must never be
// copied into UCI, generated core config, UI metadata or logs.
function connection(source, outbound) {
    let key = identity.connection_key(outbound);
    return key == "" ? "" : sprintf("%J", [ source, key ]);
}

function previous_connections(source, outbound) {
    let password = parser.legacy_uri_password(outbound);
    let missing_transport = parser.legacy_uri_transport(outbound);
    if (password == null && !missing_transport)
        return null;

    let result = [];
    if (password != null)
        push(result, connection(source, { ...outbound, password }));
    if (missing_transport) {
        let previous = { ...outbound };
        delete previous.transport;
        push(result, connection(source, previous));
        if (password != null)
            push(result, connection(source, { ...previous, password }));
    }
    return result;
}

function path(rule) {
    if (match(rule, /^[A-Za-z0-9_-]+$/) == null)
        die("Invalid filter binding rule\n");
    return CACHE + "/" + rule + ".filter-bindings";
}

function read(rule) {
    return common.object_or_empty(common.read_json_file(path(rule)));
}

function candidates(section) {
    let result = [];
    let index_value = 0;
    for (let source in connections.subscription_urls(section)) {
        index_value++;
        let file = section[".name"] + "-subscription-" + index_value + ".json";
        let feed = common.read_json_file(RUNTIME + "/" + file) || common.read_json_file(CACHE + "/" + file);
        let prefix = connections.subscription_node_prefix(section, source);
        for (let outbound in parser.repair_cached_outbounds(common.array_or_empty(feed?.outbounds), feed?.format)) {
            let key = connection(source, outbound);
            if (key == "")
                continue;
            let name = outbound.remark || outbound.tag;
            if (!name)
                continue;
            push(result, { name: prefix != "" ? prefix + " " + name : name, key,
                hidden: common.bool_option(outbound, "__forkop_hidden", false),
                previous_keys: previous_connections(source, outbound) });
        }
    }
    return result;
}

function identity_repairs(candidates, previous) {
    let exact = {}, repairs = {};
    for (let candidate in candidates) {
        exact[candidate.key] = true;
        for (let previous in candidate.previous_keys || []) {
            repairs[previous] ||= {};
            repairs[previous][candidate.key] = true;
        }
    }
    // A fresh feed no longer carries local repair evidence. Transfer only
    // an unambiguous old mapping whose repaired identity still exists.
    if (previous && previous !== candidates) {
        let old = identity_repairs(previous);
        for (let key, targets in old.repairs) {
            if (old.exact[key]) {
                delete repairs[key];
                continue;
            }
            let choices = keys(targets);
            if (length(choices) == 1 && exact[choices[0]]) {
                repairs[key] ||= {};
                repairs[key][choices[0]] = true;
            }
        }
    }
    return { exact, repairs };
}

function apply_identity_repairs(bound_keys, repairs) {
    let result = [];
    for (let key in bound_keys) {
        let choices = keys(repairs.repairs[key] || {});
        let bound = !repairs.exact[key] && length(choices) == 1 ? choices[0] : key;
        if (index(result, bound) < 0)
            push(result, bound);
    }
    return result;
}

function migrate_identity_keys(bound_keys, candidates) {
    return apply_identity_repairs(bound_keys, identity_repairs(candidates));
}

function migrate_identity_bindings(bindings, candidates) {
    if (length(keys(bindings))) {
        let repairs = identity_repairs(candidates);
        for (let name, bound in bindings)
            bindings[name] = apply_identity_repairs(bound, repairs);
    }
    return bindings;
}

// A provider may change an endpoint address without changing the selected node.
// Keep source, credentials, TLS and transport strict; only server may differ.
function address_profile(key) {
    try {
        let parts = json(key);
        if (type(parts) != "array" || length(parts) != 2)
            return "";
        let outbound = json(parts[1]);
        if (!outbound.server)
            return "";
        outbound.server = "address-migration";
        return connection(parts[0], outbound);
    }
    catch (e) { return ""; }
}

function candidate_index(candidates) {
    let by_key = {}, by_name = {};
    for (let position, candidate in candidates) {
        by_name[candidate.name] ||= [];
        push(by_name[candidate.name], candidate);
        by_key[candidate.key] ||= { position, names: {}, visible: {} };
        let entry = by_key[candidate.key];
        entry.names[candidate.name] = true;
        if (!candidate.hidden) {
            entry.first_visible ||= candidate;
            entry.visible[candidate.name] ||= candidate;
        }
    }
    return { by_key, by_name };
}

function migrate_address(bound_keys, name, previous, next) {
    // Multiple selected connections or duplicate names are ambiguous. Exact
    // identity matches always win, including a surviving node renamed elsewhere.
    if (length(bound_keys) != 1 || next.by_key[bound_keys[0]])
        return bound_keys;
    let profile = address_profile(bound_keys[0]);
    if (profile == "")
        return bound_keys;
    let targets = next.by_name[name] || [];
    if (length(targets) != 1 || address_profile(targets[0].key) != profile)
        return bound_keys;
    // Do not steal a different existing connection during a rename/removal.
    let old_target = previous.by_key[targets[0].key];
    if (old_target && (previous.by_key[bound_keys[0]] || !old_target.names[name] ||
        length(keys(old_target.names)) > 1))
        return bound_keys;
    return [ targets[0].key ];
}

function display_matches(bound_keys, next, selected_name) {
    let matched = filter(bound_keys, key => next.by_key[key]);
    sort(matched, (a, b) => next.by_key[a].position - next.by_key[b].position);
    // Preserve the selected label when only hidden transport dependencies survive.
    return map(matched, key => next.by_key[key].visible[selected_name] ||
        next.by_key[key].first_visible || { name: selected_name, key });
}

// Resolve against the OLD feed before considering any new names. In particular,
// simultaneous A->B / B->A renames must not cascade through string replacements.
function reconcile(values, saved, previous, next, indexes) {
    let records = [];
    let names = [];
    if (!length(list(values)))
        return { names, records };
    indexes ||= {};
    let records_by_name = {}, saved_by_name = {};
    let previous_index = indexes.previous ||= candidate_index(previous);
    let next_index = previous === next ? previous_index : (indexes.next ||= candidate_index(next));
    let original = length(previous) ? previous_index : next_index;
    let repairs = indexes.repairs ||= identity_repairs(next, previous);
    for (let record in list(saved))
        saved_by_name[record.name] = record.keys;
    for (let name in list(values)) {
        let keys = saved_by_name[name] ?? map(original.by_name[name] || [], candidate => candidate.key);
        keys = migrate_address(apply_identity_repairs(keys, repairs), name, previous_index, next_index);
        let matches = display_matches(keys, next_index, name);
        // Keep a tombstone if the selected connection disappears. A new owner
        // of its name must not take over an existing selection.
        let next_names = length(matches) ? map(matches, candidate => candidate.name) : [ name ];
        let missing = filter(keys, key => !next_index.by_key[key]);
        if (length(matches) && length(missing))
            push(next_names, name);
        if (!length(keys)) {
            // Names may also select manually configured proxies or provider
            // groups. They have no subscription connection to pin here.
            if (index(names, name) < 0)
                push(names, name);
            continue;
        }
        for (let next_name in next_names) {
            let selected_keys = map(filter(matches, candidate => candidate.name == next_name), candidate => candidate.key);
            if (next_name == name)
                selected_keys = [ ...selected_keys, ...missing ];
            let record = records_by_name[next_name];
            if (record == null) {
                record = { name: next_name, keys: [] };
                records_by_name[next_name] = record;
                push(records, record);
                push(names, next_name);
            }
            for (let key in selected_keys)
                if (index(record.keys, key) < 0)
                    push(record.keys, key);
        }
    }
    return { names, records };
}

function urltest_key(section, id) {
    return "urltest:" + section[".name"] + ":" + id;
}

function priority_key(id) {
    return "priority:" + id;
}

function descriptors(section) {
    let result = [];
    for (let id in connections.urltests(section)) {
        let settings = connections.urltest_settings(section, id);
        let child = settings[".name"];
        for (let side in [ "include", "exclude" ]) {
            let field = side + "_outbounds";
            let legacy = "urltest_" + field;
            let nested = !child && settings[legacy] != null;
            let values = side == "include" ? connections.urltest_include_outbounds(section, id) :
                connections.urltest_exclude_outbounds(section, id);
            push(result, { key: urltest_key(section, id), side, values,
                owner: child || section[".name"],
                field: child ? (settings[field] != null ? field : settings[legacy] != null ? legacy : field) :
                    nested ? "urltest_settings" : legacy,
                nested: nested ? id : "", nested_field: legacy });
        }
    }
    for (let group in connections.priority_groups(section))
        for (let id in connections.priority_levels(group))
            for (let side in [ "include", "exclude" ]) {
                let child = uci.get_all(CONFIG, id);
                let field = side + "_outbounds";
                if (side == "include" && child?.include_outbounds == null && child?.server_name != null)
                    field = "server_name";
                push(result, { key: priority_key(id), side,
                    values: side == "include" ? connections.priority_level_include_outbounds(group, id) :
                        connections.priority_level_exclude_outbounds(group, id), owner: id, field, nested: "" });
            }
    return result;
}

function selected_aliases(section, source) {
    let prefix = connections.subscription_node_prefix(section, source);
    if (prefix != "")
        prefix += " ";
    let result = {};
    for (let item in descriptors(section))
        for (let name in list(item.values))
            if (type(name) == "string" && substr(name, 0, length(prefix)) == prefix)
                result[substr(name, length(prefix))] = true;
    return result;
}

function snapshot(section) {
    let items = descriptors(section);
    let has_selections = length(filter(items, item => length(list(item.values)))) > 0;
    return { section, previous: has_selections ? candidates(section) : [], descriptors: items,
        has_selections, saved: read(section[".name"]) };
}

function publish(target, value) {
    let text = sprintf("%J\n", value);
    if (fs.readfile(target) == text)
        return true;
    return common.secure_private_dir(CACHE) && common.write_private_file(target + ".new", text) != null &&
        fs.rename(target + ".new", target);
}

function current_values(item) {
    let value = uci.get_all(CONFIG, item.owner)?.[item.field];
    if (item.nested != "") {
        try { value = json(value)[item.nested]?.[item.nested_field]; }
        catch (e) { return []; }
    }
    return list(value);
}

function binding_records(saved, side, values) {
    if (saved?.["_" + side + "_values"] == null ||
        sprintf("%J", saved["_" + side + "_values"]) == sprintf("%J", list(values)))
        return list(saved?.[side]);
    let previous = saved?.["_" + side + "_previous"];
    if (sprintf("%J", previous?.values) == sprintf("%J", list(values)))
        return list(previous.records);
    return [];
}

function set_values(item, value) {
    let option = CONFIG + "." + item.owner + "." + item.field;
    if (item.nested != "") {
        let settings = json(uci.get(option));
        settings[item.nested] ||= {};
        settings[item.nested][item.nested_field] = value;
        value = sprintf("%J", settings);
    }
    return uci.set(option, value, true);
}

function ownership(item) {
    let owner = uci.get_all(CONFIG, item.owner);
    let parent = owner?.group ? uci.get_all(CONFIG, owner.group) : null;
    return [ owner?.[".type"], owner?.section, owner?.group, parent?.[".type"], parent?.section ];
}

// One reconciliation per rule per batch. Save only the migrated fields and
// the private binding sidecar, before either can become visible to generation.
function journal(dir, rule, target, changes) {
    let file = dir + "/" + rule + ".filters";
    let previous = fs.readfile(target);
    if ((previous == null && fs.stat(target) != null) || fs.stat(file) != null)
        return false;
    for (let change in changes) {
        let item = change.item;
        change.ownership = ownership(item);
        change.original = item.nested == "" ? uci.get_all(CONFIG, item.owner)[item.field] : item.values;
    }
    return common.secure_private_dir(dir) &&
        common.write_private_json_file(file + ".new", { previous, changes }) != null &&
        fs.rename(file + ".new", file);
}

// Keep the journal until the whole batch has been rolled back. Retrying is
// safe: never overwrite a selector the user has since changed in LuCI.
function rollback(dir) {
    let files = fs.glob(dir + "/*.filters") || [];
    if (!length(files))
        return true;
    if (!uci.reload(CONFIG))
        return false;
    let changed = false;
    for (let file in files) {
        let entry = match(fs.basename(file), /^([A-Za-z0-9_-]+)\.filters$/);
        let saved = common.read_json_file(file);
        if (!entry || type(saved?.changes) != "array" || !exists(saved, "previous"))
            return false;
        for (let change in saved.changes) {
            if (sprintf("%J", ownership(change.item)) != sprintf("%J", change.ownership) ||
                sprintf("%J", current_values(change.item)) != sprintf("%J", change.names))
                continue;
            if (!set_values(change.item, change.original))
                return false;
            changed = true;
        }
        let target = path(entry[1]);
        if (saved.previous == null) {
            if (fs.stat(target) != null && !fs.unlink(target))
                return false;
        }
        else if (fs.readfile(target) !== saved.previous &&
            (common.write_private_file(target + ".new", saved.previous) == null ||
                !fs.rename(target + ".new", target)))
            return false;
    }
    return !changed || uci.commit(CONFIG, true);
}

function finish(before, rollback_dir) {
    if (!uci.reload(CONFIG))
        return { ok: false, changed: false };
    let next = before.has_selections ? candidates(before.section) : [];
    let indexes = {}, old_indexes = {};
    let saved = {};
    let changes = [];
    for (let item in before.descriptors) {
        // A concurrent user edit wins over an in-flight subscription update.
        if (sprintf("%J", current_values(item)) != sprintf("%J", list(item.values)))
            continue;
        let result = reconcile(item.values, binding_records(before.saved[item.key], item.side, item.values), before.previous, next, indexes);
        saved[item.key] ||= {};
        saved[item.key][item.side] = result.records;
        saved[item.key]["_" + item.side + "_values"] = result.names;
        if (sprintf("%J", result.names) != sprintf("%J", list(item.values)))
            push(changes, { item, names: result.names });
    }
    let committed_saved = json(sprintf("%J", saved));
    // Stage both versions, keyed by the complete configured name list. This
    // distinguishes swaps as well as simple renames across a failed UCI commit.
    for (let item in before.descriptors) {
        let records = saved[item.key]?.[item.side];
        if (type(records) != "array")
            continue;
        if (sprintf("%J", saved[item.key]["_" + item.side + "_values"]) == sprintf("%J", list(item.values)))
            continue;
        let old = reconcile(item.values, binding_records(before.saved[item.key], item.side, item.values),
            before.previous, before.previous, old_indexes);
        saved[item.key]["_" + item.side + "_previous"] = { values: list(item.values), records: old.records };
    }
    let target = path(before.section[".name"]);
    if (rollback_dir && (length(changes) || fs.readfile(target) != sprintf("%J\n", saved)) &&
        !journal(rollback_dir, before.section[".name"], target, changes))
        return { ok: false, changed: false };
    if (!publish(target, saved))
        return { ok: false, changed: false };
    for (let change in changes)
        if (!set_values(change.item, change.names))
            return { ok: false, changed: false };
    if (length(changes) && !uci.commit(CONFIG, true))
        return { ok: false, changed: false };
    if (!publish(target, committed_saved))
        return { ok: false, changed: false };
    return { ok: true, changed: length(changes) > 0 };
}

function bound_names(saved, side, values) {
    let result = {};
    for (let record in binding_records(saved, side, values))
        result[record.name] = record.keys;
    return result;
}

return { connection, previous_connections, migrate_identity_keys, migrate_identity_bindings,
    candidates, reconcile, snapshot, selected_aliases, finish, rollback, read, urltest_key, priority_key, bound_names };
