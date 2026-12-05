let fs = require("fs");
let common = require("core.common");
let constants = require("core.constants");
let uci = require("core.uci");
let cgroups = require("core.service_cgroup");
let process_memory = require("core.process_memory");

const CONFIG = getenv("FORKOP_CONFIG_NAME") || "forkop";
const CHAIN = "service_bypass";
const TABLE = constants.NFT_TABLE_NAME;

function read_json(command) {
    let pipe = fs.popen(command + " 2>/dev/null", "r");
    if (!pipe)
        return null;
    let output = pipe.read("all");
    if (pipe.close() != 0 || !output)
        return null;
    try { return json(output); }
    catch (e) { return null; }
}

function valid_name(name) {
    return match(name, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$/) &&
        !match(name, /^forkop([.-]|$)/);
}

function selected() {
    let names = [];
    for (let name in common.list_option(uci.get_all(CONFIG, "settings"), "bypass_services"))
        if (type(name) == "string" && valid_name(name) && index(names, name) < 0)
            push(names, name);
    return names;
}

function belongs_to_service(pid, roots) {
    while (int(pid) > 1) {
        if (roots[pid])
            return true;
        let parent = match(fs.readfile("/proc/" + pid + "/status") || "", /\nPPid:[ \t]+([0-9]+)\n/);
        if (!parent || parent[1] == pid)
            return false;
        pid = parent[1];
    }
    return false;
}

function service_groups(name, service) {
    let roots = {};
    for (let instance in values(service?.instances || {}))
        if (instance.running && type(instance.pid) == "int" && instance.pid > 1)
            roots["" + instance.pid] = true;
    let groups = {};
    let prefix = "/services/" + name + "/";
    for (let pid in keys(roots)) {
        let path = cgroups.process_cgroup(pid);
        if (substr(path, 0, length(prefix)) != prefix)
            return null;
        if (groups[path])
            continue;
        let inode = cgroups.inode(path);
        if (!inode || !cgroups.dedicated_cgroup(path, (member) => belongs_to_service(member, roots)) ||
            inode != cgroups.inode(path))
            return null;
        groups[path] = inode;
    }
    return groups;
}

function chain_rules() {
    if (!match(TABLE, /^[A-Za-z_][A-Za-z0-9_]*$/))
        return null;
    let info = read_json("nft -j list chain inet " + TABLE + " " + CHAIN);
    if (!info)
        return null;
    let rules = [];
    for (let entry in info.nftables || [])
        if (entry.rule)
            push(rules, entry.rule.comment || "");
    return sort(rules);
}

function build_rules(name, groups) {
    let rules = {};
    for (let path in keys(groups)) {
        let relative = substr(path, 1);
        let id = name + ":" + groups[path];
        rules[id] = "socket cgroupv2 level " + length(split(relative, "/")) +
            ' "' + relative + '" counter accept comment "' + id + '"';
    }
    return rules;
}

function desired_rules(configured) {
    let desired = {};
    if (!length(configured))
        return desired;

    let services = process_memory.ubus_services();
    if (services == null)
        return null;
    for (let name in configured) {
        let rules = build_rules(name, service_groups(name, services[name]) || {});
        for (let id in keys(rules))
            desired[id] = rules[id];
    }
    return desired;
}

function rule_commands(table, desired, ids) {
    let commands = "";
    for (let id in ids)
        commands += "add rule inet " + table + " " + CHAIN + " " + desired[id] + "\n";
    return commands;
}

function candidate_rules(table) {
    if (!match(table, /^[A-Za-z_][A-Za-z0-9_]*$/))
        return "";
    let desired = desired_rules(selected());
    return desired == null ? null : rule_commands(table, desired, sort(keys(desired)));
}

function socket_support() {
    if (!fs.stat("/sys/fs/cgroup/services"))
        return "unavailable";
    let pipe = fs.popen("nft -c -f - 2>/dev/null", "w");
    if (!pipe)
        return "missing";
    let table = "forkop_service_bypass_probe";
    let batch = "add table inet " + table + "\n" +
        "add chain inet " + table + " output { type route hook output priority -150; }\n" +
        "add rule inet " + table + " output socket cgroupv2 level 1 \"services\" accept\n";
    let written = pipe.write(batch);
    return pipe.close() == 0 && written == length(batch) ? "ready" : "missing";
}

function status() {
    let configured = selected();
    let services = process_memory.ubus_services();
    if (services == null)
        return null;
    let names = sort(keys(services));
    for (let name in configured)
        if (index(names, name) < 0)
            push(names, name);
    let active = chain_rules() || [];
    let result = [];
    for (let name in names) {
        if (!valid_name(name))
            continue;
        let groups = service_groups(name, services[name]);
        let ids = keys(build_rules(name, groups || {}));
        let state = !services[name] ? "missing" : groups == null ? "shared" :
            !length(ids) ? "stopped" : "ready";
        if (state == "ready" && index(configured, name) >= 0) {
            state = "active";
            for (let id in ids)
                if (index(active, id) < 0)
                    state = "pending";
        }
        push(result, { name, state });
    }
    return { services: result, support: socket_support() };
}

function reconcile(configured) {
    let rejected_batch = "";
    for (let attempt = 0; attempt < 2; attempt++) {
        let current = chain_rules();
        if (current == null)
            return false;
        let desired = desired_rules(configured);
        if (desired == null)
            return false;
        let ids = sort(keys(desired));
        if (join("\n", current) == join("\n", ids))
            return true;

        let batch = "flush chain inet " + TABLE + " " + CHAIN + "\n" +
            rule_commands(TABLE, desired, ids);
        if (batch == rejected_batch)
            return false;
        let pipe = fs.popen("nft -f - 2>/dev/null", "w");
        if (!pipe)
            return false;
        let written = pipe.write(batch);
        if (pipe.close() == 0 && written == length(batch))
            return true;

        // A cgroup can disappear before nft looks it up. The atomic failure
        // leaves the existing chain intact. Retry once with fresh cgroup IDs.
        rejected_batch = batch;
    }
    return false;
}

return { CHAIN, selected, status, candidate_rules, reconcile, socket_support };
