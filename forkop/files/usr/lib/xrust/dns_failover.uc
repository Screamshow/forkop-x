#!/usr/bin/env ucode

let fs = require("fs");
let uci_core = require("core.uci");
let common = require("core.common");
let duration = require("core.duration");
let core_ip = require("core.ip");
let bootstrap_endpoint = require("dns.bootstrap_endpoint");
let runtime_dns = require("xrust.dns");
let provider_dns = require("xrust.provider_dns");
let connections = require("config.connections");
let worker_identity = require("core.worker_identity");
let runtime_health = require("core.runtime_health");

const CONFIG_NAME = getenv("FORKOP_CONFIG_NAME") || "forkop";
const LIB_DIR = getenv("FORKOP_LIB") || "/usr/lib/forkop";
const RUNTIME_STATE_DIR = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const STATE_FILE = getenv("FORKOP_DNS_FAILOVER_STATE_FILE") || RUNTIME_STATE_DIR + "/dns-failover.json";
const SECTION_CACHE_DIR = getenv("FORKOP_SECTION_CACHE_DIR") || RUNTIME_STATE_DIR + "/section-cache";
const PID_FILE = getenv("FORKOP_DNS_FAILOVER_PID_FILE") || RUNTIME_STATE_DIR + "/dns-failover.pid";
const DNS_FAILOVER_UC = getenv("FORKOP_DNS_FAILOVER_UC") || LIB_DIR + "/xrust/dns_failover.uc";
const SERVICE_BIN = getenv("FORKOP_BIN") || "/usr/bin/forkop";
const CHECK_DOMAIN = "example.com";
const STATE_UC = LIB_DIR + "/service/state.uc";
const CORE_GRACE_SECONDS = 90;
const WAN_RELOAD_RETRY_SECONDS = 60;

function as_string(value) {
    return value == null ? "" : "" + value;
}

function shell_quote(value) {
    return "'" + replace(as_string(value), /'/g, "'\\''") + "'";
}

function command_from_args(args) {
    let result = [];
    for (let arg in args)
        push(result, shell_quote(arg));
    return join(" ", result);
}

function command_status(command) {
    let status = int(system(command));
    return status > 255 ? int(status / 256) : status;
}

function command_success_from_args(args) {
    return command_status(command_from_args(args) + " >/dev/null 2>&1") == 0;
}

function command_output_from_args(args) {
    let pipe = fs.popen(command_from_args(args), "r");
    if (!pipe)
        return "";
    let data = pipe.read("all");
    let status = pipe.close();
    return status == 0 && data != null ? as_string(data) : "";
}

function settings() {
    return common.object_or_empty(uci_core.get_all(CONFIG_NAME, "settings"));
}

function ensure_dir(path) {
    return command_success_from_args([ "mkdir", "-p", path ]);
}

function remove_file(path) {
    try {
        fs.unlink(as_string(path));
    }
    catch (e) {
    }
}

function write_state(path, value) {
    if (!ensure_dir(RUNTIME_STATE_DIR))
        return false;
    let stamp = clock();
    let temporary = as_string(path) + ".tmp." + as_string(stamp[0]) + "." + as_string(stamp[1]);
    if (common.write_private_json_file(temporary, value) == null || !fs.rename(temporary, path)) {
        remove_file(temporary);
        return false;
    }
    return true;
}

function log_message(message, level) {
    command_success_from_args([ "logger", "-t", "forkop", "[" + as_string(level || "info") + "] DNS failover: " + as_string(message) ]);
}

function duration_seconds(value, fallback) {
    return duration.ceil_seconds(value, fallback);
}

function probe_timeout(settings_value) {
    return duration_seconds(settings_value, 2);
}

function failure_threshold(settings_value) {
    let value = int(as_string(settings_value));
    return value > 0 ? value : 3;
}

function probe_port(kind, index_value, timeout_seconds, state) {
    let probe = runtime_dns.health_probe(kind, index_value, state);
    let options = probe.source == "" ? [] : [ "-b", probe.source ];
    let args = [
        "dig", ...options, "-p", as_string(probe.port),
        "@" + runtime_dns.DNS_HEALTH_ADDRESS,
        CHECK_DOMAIN, "A", "+short",
        "+timeout=" + as_string(timeout_seconds), "+tries=1"
    ];
    for (let line in split(command_output_from_args(args), "\n"))
        if (core_ip.valid_ipv4(trim(as_string(line))))
            return true;
    return false;
}

function probe_canonical_main(timeout_seconds) {
    return probe_port("active", 0, timeout_seconds);
}

function verification_plan(previous, candidate) {
    previous = common.object_or_empty(previous);
    candidate = common.object_or_empty(candidate);
    return {
        main: int(candidate.main_index || 0) != int(previous.main_index || 0),
        bootstrap: int(candidate.bootstrap_index || 0) != int(previous.bootstrap_index || 0) &&
            length(candidate.bootstrap_servers || []) > 1
    };
}

function verify_state(path, preflight, report) {
    let previous = common.read_json_file(STATE_FILE);
    let state = runtime_dns.failover_selection(previous, common.read_json_file(path));
    if (state == null) {
        if (report) log_message("candidate no longer matches applied DNS settings", "warn");
        return false;
    }

    let plan = verification_plan(previous, state);
    let timeout_seconds = probe_timeout(previous.health?.timeout || runtime_dns.health_settings(settings()).timeout);
    for (let tag, entry in (state.section_dns || {}))
        if (entry.active != previous.section_dns[tag].active &&
            !probe_port(tag, preflight ? entry.active : length(entry.values), timeout_seconds, state))
            return false;
    // Before publishing, the main candidate still uses the current bootstrap.
    // A simultaneous bootstrap change must verify main after both are applied.
    let main_ok = !plan.main || (preflight
        ? plan.bootstrap || probe_port("main", state.main_index, timeout_seconds, state)
        : probe_canonical_main(timeout_seconds));
    if (!main_ok) {
        if (report) log_message((preflight ? "preflight" : "runtime") +
            " main DNS probe failed for priority " + as_string(state.main_index + 1) + " (" + state.dns_type + ")", "warn");
        return false;
    }
    if (plan.bootstrap && !probe_port("bootstrap", state.bootstrap_index, timeout_seconds, state)) {
        if (report) log_message((preflight ? "preflight" : "runtime") +
            " bootstrap DNS probe failed for priority " + as_string(state.bootstrap_index + 1), "warn");
        return false;
    }
    return true;
}

function commit_state(path) {
    let state = runtime_dns.failover_selection(common.read_json_file(STATE_FILE), common.read_json_file(path));
    return state != null && write_state(STATE_FILE, state);
}

function now_seconds() {
    return int(clock(true)[0]);
}

function choose_index(kind, state, current_index, timeout_seconds, recovery) {
    let values = state.section_dns?.[kind]?.values ||
        (kind == "main" ? state.main_servers : state.bootstrap_servers);
    if (length(values) <= 1)
        return { index: 0, reason: "single", alive: recovery || kind != "main" ||
            length(values) == 0 || probe_canonical_main(timeout_seconds) };

    if (recovery) {
        for (let i = 0; i < current_index; i++)
            if (probe_port(kind, i, timeout_seconds, state))
                return { index: i, reason: "recovery", alive: true };
        return { index: current_index, reason: "unchanged", alive: true };
    }

    if (probe_port(kind, current_index, timeout_seconds, state))
        return { index: current_index, reason: "alive", alive: true };

    for (let i = 0; i < length(values); i++) {
        if (i == current_index)
            continue;
        if (probe_port(kind, i, timeout_seconds, state))
            return { index: i, reason: i < current_index ? "recovery" : "active_dead", alive: true };
    }
    return { index: current_index, reason: "all_down", alive: false };
}

function clone_state(value) {
    return json(sprintf("%J", value));
}

function apply_selections(state, selections) {
    let candidate = clone_state(state);
    let changed = [];
    for (let kind in [ "bootstrap", "main" ]) {
        let selected = common.object_or_empty(common.object_or_empty(selections)[kind]);
        if (selected.index == null)
            continue;
        let key = kind == "main" ? "main_index" : "bootstrap_index";
        if (int(candidate[key]) == int(selected.index))
            continue;
        candidate[key] = int(selected.index);
        push(changed, { kind, selected });
    }
    for (let tag, entry in (candidate.section_dns || {})) {
        let selected = selections[tag];
        if (selected && selected.index != entry.active) {
            entry.active = selected.index;
            push(changed, { kind: tag, selected });
        }
    }
    if (length(changed) == 0)
        return true;

    let stamp = clock();
    let candidate_path = STATE_FILE + ".candidate." + as_string(stamp[0]) + "." + as_string(stamp[1]);
    if (!write_state(candidate_path, candidate))
        return false;

    let status = command_status(command_from_args([ SERVICE_BIN, "dns_failover_apply", candidate_path ]) + " >/dev/null 2>&1");
    remove_file(candidate_path);
    if (status != 0)
        return false;

    state.section_dns = candidate.section_dns;
    state.main_index = candidate.main_index;
    state.bootstrap_index = candidate.bootstrap_index;
    for (let item in changed) {
        let values = state.section_dns?.[item.kind]?.values ||
            (item.kind == "main" ? state.main_servers : state.bootstrap_servers);
        let selected = item.selected;
        let address = values[selected.index];
        if (item.kind == "bootstrap")
            address = bootstrap_endpoint.parse(address, state.bootstrap_dns_type || "udp", true)?.authority || "unknown endpoint";
        log_message("switched " + item.kind + " DNS to priority " + as_string(selected.index + 1) + " (" + address + ", " + selected.reason + ")", "info");
    }
    return true;
}

function failover_confirmed(failures, kind, current_index, selected, threshold) {
    if (selected.alive && int(selected.index) == int(current_index)) {
        failures[kind] = 0;
        return false;
    }

    failures[kind] = int(failures[kind] || 0) + 1;
    return failures[kind] >= threshold;
}

// Only confirmed loss of every main resolver warrants a user-facing error.
// Bootstrap failure alone does not imply loss of working DNS transports.
function update_dns_outage(outage, available, threshold) {
    if (available) {
        if (outage.reported)
            log_message("DNS availability restored", "info");
        outage.failures = 0;
        outage.reported = false;
        return;
    }
    outage.failures++;
    if (outage.failures >= threshold && !outage.reported) {
        log_message("all configured main DNS servers are unavailable", "error");
        outage.reported = true;
    }
}

function applied_worker_state(preserve_applied) {
    let previous = common.read_json_file(STATE_FILE);
    if (preserve_applied && previous?.version == 1)
        return previous;
    let generated = common.read_json_file(SECTION_CACHE_DIR + "/" + runtime_dns.APPLIED_DNS_CACHE_NAME);
    if (generated?.version == 1)
        return generated;

    // Keep compatibility with a running configuration from before the
    // generator supplied an applied snapshot.
    let cfg = settings();
    let state = runtime_dns.normalize_state(cfg, previous);
    state.config_path = common.option(cfg, "config_path", "");
    state.health = runtime_dns.health_settings(cfg);
    state.inherited_tunnel_dns = [];
    for (let section in uci_core.section_objects(CONFIG_NAME, "section"))
        if (connections.native_tunnel_dns_address(section) == "")
            push(state.inherited_tunnel_dns, runtime_dns.tunnel_dns_tag(section[".name"]));
    return state;
}

function select_sections(state, selections, failures, timeout, threshold, recovery) {
    for (let tag, entry in (state.section_dns || {})) {
        let selected = choose_index(tag, state, entry.active, timeout, recovery);
        if ((recovery || failover_confirmed(failures, tag, entry.active, selected, threshold)) &&
            selected.index != entry.active)
            selections[tag] = selected;
    }
}

function worker() {
    let state = common.read_json_file(STATE_FILE);
    if (state?.version != 1)
        return 1;

    let health = state.health || runtime_dns.health_settings(settings());
    let active_interval = duration_seconds(health.interval, 10);
    let recovery_interval = duration_seconds(health.recovery_interval, 60);
    let timeout_seconds = probe_timeout(health.timeout);
    let threshold = failure_threshold(health.failure_threshold);
    let next_active = now_seconds();
    let next_recovery = now_seconds() + recovery_interval;
    let bootstrap_all_down = false;
    let outage = { failures: 0, reported: false };
    let active_failures = { main: 0, bootstrap: 0 };
    let observed_runtime = null;
    let requested_wan = "";
    let wan_retry_at = 0;
    let parallel = state.dns_query_mode == "parallel";
    let ordered = !parallel || length(state.section_dns || {});
    let monitor_wan = state.provider || type(state.ntp_wan_routes) == "array";

    while (true) {
        let now = now_seconds();
        // Keep monitoring the applied config until a successful transition
        // replaces this worker. UCI may already contain an unapplied edit.
        if (monitor_wan && now >= next_active) {
            // Refresh the applied WAN routes, independently of any draft UCI
            // edits. Manual encrypted DNS may need new plain DNS for NTP.
            let expected = state.provider ? runtime_dns.state_template({ dns_use_provider: "1",
                dns_query_mode: state.dns_query_mode || "sequential" }) : null;
            let wan = sprintf("%J", state.provider ? expected.provider_routes : provider_dns.discover());
            let unchanged = state.provider ? runtime_dns.state_matches(expected, state) :
                wan == sprintf("%J", state.ntp_wan_routes);
            if (unchanged)
                requested_wan = "";
            else if (!state.provider || length(expected.main_servers) > 0) {
                if (wan != requested_wan || now >= wan_retry_at) {
                    requested_wan = wan;
                    wan_retry_at = now + max(WAN_RELOAD_RETRY_SECONDS, 3 * active_interval);
                    log_message("WAN DNS or mwan3 availability changed; regenerating DNS routes", "info");
                    command_status("(sleep 1; " + command_from_args([ SERVICE_BIN, "reload" ]) +
                        ") >/dev/null 2>&1 1000>&- &");
                }
            }
        }

        if (monitor_wan && !length(state.section_dns || {}) && length(state.main_servers) <= 1 && length(state.bootstrap_servers) <= 1) {
            next_active = now + active_interval;
            command_success_from_args([ "sleep", as_string(active_interval) ]);
            continue;
        }

        if (now >= next_active || (ordered && now >= next_recovery)) {
            let provenance = null;
            try {
                provenance = json(command_output_from_args([ "ucode", "-L", LIB_DIR, STATE_UC, "sing-box-runtime-provenance" ]));
            }
            catch (e) {}
            let observed = runtime_health.observe_runtime(observed_runtime, provenance, int(clock(true)[0]), CORE_GRACE_SECONDS);
            observed_runtime = observed.state;
            if (!observed.ready) {
                active_failures = { main: 0, bootstrap: 0 };
                bootstrap_all_down = false;
                outage.failures = 0;
                next_active = now + active_interval;
                next_recovery = now + recovery_interval;
                command_success_from_args([ "sleep", "1" ]);
                continue;
            }
        }

        if (now >= next_active) {
            let bootstrap = parallel
                ? { alive: probe_port("bootstrap", 0, timeout_seconds, state) }
                : choose_index("bootstrap", state, int(state.bootstrap_index), timeout_seconds, false);
            if (!bootstrap.alive && !bootstrap_all_down)
                log_message("all configured bootstrap DNS servers are unavailable", "warn");
            bootstrap_all_down = !bootstrap.alive;
            let main = parallel
                ? { alive: probe_canonical_main(timeout_seconds) }
                : choose_index("main", state, int(state.main_index), timeout_seconds, false);
            update_dns_outage(outage, main.alive, threshold);

            let selections = {};
            if (!parallel) {
                let bootstrap_ready = failover_confirmed(
                    active_failures, "bootstrap", state.bootstrap_index, bootstrap, threshold
                );
                if (bootstrap.index != int(state.bootstrap_index) && bootstrap_ready)
                    selections.bootstrap = bootstrap;
                let main_ready = failover_confirmed(
                    active_failures, "main", state.main_index, main, threshold
                );
                if (main.index != int(state.main_index) && main_ready)
                    selections.main = main;
            }
            select_sections(state, selections, active_failures, timeout_seconds, threshold, false);
            if (length(selections) && apply_selections(state, selections))
                for (let key in keys(selections))
                    active_failures[key] = 0;
            next_active = now_seconds() + active_interval;
        }

        if (ordered && now >= next_recovery) {
            let selections = {};
            if (!parallel) {
                for (let kind in [ "bootstrap", "main" ]) {
                    let current = state[kind + "_index"];
                    let selected = choose_index(kind, state, current, timeout_seconds, true);
                    if (selected.index != current)
                        selections[kind] = selected;
                }
            }
            select_sections(state, selections, active_failures, timeout_seconds, threshold, true);
            let has_changes = length(selections);
            let applied = has_changes && apply_selections(state, selections);
            let completed = now_seconds();
            if (has_changes && applied) {
                for (let key in keys(selections))
                    active_failures[key] = 0;
                next_active = completed + active_interval;
            }
            next_recovery = completed + recovery_interval;
        }

        command_success_from_args([ "sleep", "1" ]);
    }
}

function stop_runtime() {
    return worker_identity.stop(PID_FILE, DNS_FAILOVER_UC, LIB_DIR) ? 0 : 1;
}

function start_runtime(preserve_applied, config_path) {
    if (stop_runtime() != 0)
        return 1;
    let previous = common.read_json_file(STATE_FILE);
    let applied = applied_worker_state(preserve_applied);
    let enabled = length(applied.section_dns || {}) || applied.provider || type(applied.ntp_wan_routes) == "array" ||
        length(applied.main_servers) > 1 || length(applied.bootstrap_servers) > 1;
    if (!enabled) {
        remove_file(STATE_FILE);
        return 0;
    }
    if (config_path)
        applied.config_path = config_path;
    if (!write_state(STATE_FILE, applied))
        return 1;

    let command = command_from_args([ "ucode", "-L", LIB_DIR, DNS_FAILOVER_UC, "worker" ]) +
        " >/dev/null 2>&1 1000>&- & echo $! >" + shell_quote(PID_FILE);
    if (command_status(command) == 0 && worker_identity.record_started(PID_FILE, DNS_FAILOVER_UC, LIB_DIR))
        return 0;
    stop_runtime();
    if (previous != null)
        write_state(STATE_FILE, previous);
    else
        remove_file(STATE_FILE);
    return 1;
}

function select_fixture(state_path, alive_path, kind, recovery) {
    let state = common.object_or_empty(common.read_json_file(state_path));
    let alive = common.object_or_empty(common.read_json_file(alive_path));
    let key = kind == "main" ? "main_index" : "bootstrap_index";
    let values = kind == "main" ? state.main_servers : state.bootstrap_servers;
    let current = int(state[key] || 0);
    let selected = { index: current, reason: "all_down", alive: false };
    let probe = function(index_value) { return alive[as_string(index_value)] === true || alive[as_string(index_value)] == 1; };

    if (as_string(recovery) == "1" && current > 0) {
        for (let i = 0; i < current; i++)
            if (probe(i)) {
                selected = { index: i, reason: "recovery", alive: true };
                break;
            }
    }
    else if (probe(current)) {
        selected = { index: current, reason: "alive", alive: true };
    }
    else {
        for (let i = 0; i < length(values); i++)
            if (i != current && probe(i)) {
                selected = { index: i, reason: i < current ? "recovery" : "active_dead", alive: true };
                break;
            }
    }
    common.write_json(selected);
}

let mode = ARGV[0] || "";

if (mode == "start-runtime")
    exit(start_runtime(ARGV[1] == "applied", ARGV[2]));
else if (mode == "stop-runtime")
    exit(stop_runtime());
else if (mode == "worker")
    exit(worker());
else if (mode == "verify-state")
    exit(verify_state(ARGV[1], false, ARGV[2] == "report") ? 0 : 1);
else if (mode == "probe-candidate")
    exit(verify_state(ARGV[1], true, true) ? 0 : 1);
else if (mode == "commit-state")
    exit(commit_state(ARGV[1]) ? 0 : 1);
else if (mode == "select-fixture")
    select_fixture(ARGV[1], ARGV[2], ARGV[3], ARGV[4]);
else if (mode == "verification-plan-fixture")
    common.write_json(verification_plan(common.read_json_file(ARGV[1]), common.read_json_file(ARGV[2])));
else {
    warn("Usage: xrust/dns_failover.uc <start-runtime|stop-runtime|worker|verify-state|probe-candidate|commit-state|select-fixture|verification-plan-fixture> ...\n");
    exit(1);
}
