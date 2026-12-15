// Dashboard measurements never feed the Priority state machine. A short-lived
// child owns network probes so the existing worker can keep its own deadlines.
let fs = require("fs");
let common = require("core.common");
let locks = require("core.locks");
let identity = require("core.process_identity");
let core_url = require("core.url");
let clash_api = require("xrust.clash_api");
let xrust = require("xrust.binary");
let constants = require("core.constants");

const state_dir = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const cache_path = state_dir + "/priority-latency.json";
const sweep_lock = state_dir + "/priority-latency.lock";
const reload_lock = getenv("FORKOP_RELOAD_LOCK_DIR") || "/var/run/forkop.reload.lock";
const pending = getenv("FORKOP_PENDING_RELOAD_FILE") || state_dir + "/reload.pending";
const upgrade = getenv("FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE") || state_dir + "/package-upgrade.quiesce";
const auto_lock = getenv("FORKOP_AUTOMATIC_LATENCY_TEST_LOCK_DIR") || state_dir + "/automatic-latency-test.lock";
const manual_lock = getenv("FORKOP_LATENCY_TEST_LOCK_DIR") || state_dir + "/automatic-latency-test.lock";
const clash_port = getenv("SB_CLASH_API_CONTROLLER_PORT") || constants.SB_CLASH_API_CONTROLLER_PORT || "9090";

function command(args) {
    return join(" ", map(args, arg => "'" + replace("" + arg, /'/g, "'\\''") + "'"));
}

function current_pid() {
    return split(fs.readfile("/proc/self/stat") || "", " ")[0];
}

function first_due(now) {
    return now + 15;
}

function advance_due(now, launched) {
    return now + (launched ? 1800 : 1);
}

function applied_path() {
    return trim(split(fs.readfile(xrust.APPLIED_CONFIG_PATH_FILE) || "", "\n")[0]);
}

function config_stamp(path) {
    let file = path != "" ? fs.stat(path) : null;
    return file?.type == "file" ? sprintf("%d:%d:%d:%d:%d", file.dev, file.inode,
        file.size, file.mtime, file.ctime) : null;
}

function probe_plan(groups, config) {
    let leaves = {}, seen = {}, first = {}, plan = [];
    for (let outbound in common.array_or_empty(config?.outbounds)) {
        // Interface-bound tunnels are concrete connections despite the
        // generated type. Never probe the unbound DIRECT fallback.
        if (index([ "vless", "hysteria2", "trojan", "socks", "http", "wireguard",
            "masque", "tailscale" ], outbound?.type) >= 0 ||
            (outbound?.type == "direct" && outbound.bind_interface))
            leaves[outbound.tag] = true;
    }
    for (let group in groups) {
        for (let level in group.levels) {
            for (let tag in level.outbounds) {
                if (!leaves[tag])
                    continue;
                let key = sprintf("%J", [ tag, group.health_url ]);
                if (!seen[key]) {
                    seen[key] = { tag, url: group.health_url, groups: [] };
                    if (first[tag]) {
                        first[tag].shared = true;
                        seen[key].shared = true;
                    }
                    else
                        first[tag] = seen[key];
                    push(plan, seen[key]);
                }
                if (index(seen[key].groups, group.tag) < 0)
                    push(seen[key].groups, group.tag);
            }
        }
    }
    return plan;
}

function deferred() {
    return fs.stat(pending) || fs.stat(pending + ".applying") || fs.stat(upgrade);
}

function handoff(lib) {
    if (fs.stat(pending) || fs.stat(pending + ".applying"))
        system(command([ "ucode", "-L", lib, lib + "/service/initd.uc", "drain-pending-reload" ]) + " >/dev/null 2>&1");
}

function timestamp() {
    let now = clock();
    return now[0] * 1000 + int(now[1] / 1000000);
}

function probe(target, endpoint) {
    let start = timestamp();
    let pipe = fs.popen(command([ "curl", "--max-time", "3.5", "-G", "-fs",
        endpoint + "/proxies/" + core_url.encode(target.tag) + "/delay",
        "--data-urlencode", "url=" + target.url, "--data-urlencode", "timeout=3000"
    ]) + " 2>/dev/null", "r");
    if (!pipe)
        return null;
    let output = pipe.read("all");
    let status = pipe.close();
    let sample = status == 0 ? clash_api.parse_latency(output, false) : null;
    return sample ? { delay: sample.delay, start, end: timestamp() } : null;
}

function publish(data) {
    let temp = cache_path + ".new";
    if (common.write_private_json_file(temp, data) != null && fs.rename(temp, cache_path))
        return true;
    fs.unlink(temp);
    return false;
}

function measure(plan, owner_alive, pid, lib) {
    if (!length(plan))
        return;
    let data = common.object_or_empty(common.read_json_file(cache_path));
    data.groups = common.object_or_empty(data.groups);
    data.latest = common.object_or_empty(data.latest);
    let at = 0, dirty = 0;
    let endpoint = clash_api.local_request_address() + ":" + clash_port;
    while (at < length(plan) && owner_alive()) {
        // Use the existing manual and automatic test locks and then reload,
        // like the automatic worker. Never wait while holding a lock.
        if (deferred() || !locks.acquire(manual_lock, pid)) {
            sleep(1000);
            continue;
        }
        let auto = auto_lock == manual_lock || locks.acquire(auto_lock, pid);
        let reload = auto && !deferred() && locks.acquire(reload_lock, pid);
        if (reload && !deferred() && owner_alive()) {
            let target = plan[at++];
            // Clash updates a single history slot before curl returns. Mark
            // ambiguous tags first, then publish their results immediately.
            let previous = data.latest[target.tag];
            if (target.shared)
                data.latest[target.tag] = { ...(previous || {}), pending: timestamp() };
            let marked = target.shared && publish(data);
            let sample = (!target.shared || marked) ? probe(target, endpoint) : null;
            if (target.shared) {
                if (previous)
                    data.latest[target.tag] = previous;
                else
                    delete data.latest[target.tag];
            }
            if (sample && owner_alive()) {
                // The Clash endpoint writes only its display history. Keep
                // the last successful measurement for each group's own URL.
                data.latest[target.tag] = sample;
                for (let group in target.groups) {
                    data.groups[group] ||= {};
                    data.groups[group][target.tag] = sample.delay;
                }
                dirty++;
            }
            if (owner_alive() && (marked || dirty >= 8 || (dirty && at == length(plan))) && publish(data))
                dirty = 0;
        }
        if (reload)
            locks.release(reload_lock);
        if (auto && auto_lock != manual_lock)
            locks.release(auto_lock);
        locks.release(manual_lock);
        if (reload)
            handoff(lib);
        // Give interactive actions an opportunity between measurements.
        if (at < length(plan))
            sleep(reload ? 200 : 1000);
    }
}

function run(groups, parent_pid, parent_ticks, lib) {
    let owner_alive = () => {
        if (!parent_ticks || !match("" + parent_pid, /^[1-9][0-9]*$/))
            return false;
        let process = identity.parse_stat(fs.readfile("/proc/" + parent_pid + "/stat"));
        return process?.ticks == parent_ticks && process.state != "Z";
    };
    let pid = current_pid();
    if (!owner_alive() || !locks.acquire(sweep_lock, pid))
        return;
    // An applied runtime is published by atomic rename. Stop if that
    // generation changes, even when a leaf tag is reused in the new config.
    let path = applied_path(), stamp = config_stamp(path);
    let same_runtime = () => stamp != null && owner_alive() &&
        applied_path() == path && config_stamp(path) == stamp;
    if (same_runtime())
        measure(probe_plan(groups, common.read_json_file(path)), same_runtime, pid, lib);
    locks.release(sweep_lock);
}

function clear() {
    fs.unlink(cache_path);
    fs.unlink(cache_path + ".new");
}

return { current_pid, first_due, advance_due, run, clear };
