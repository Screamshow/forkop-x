#!/usr/bin/env ucode

let fs = require("fs");
let xrust = require("xrust.binary");
let common = require("core.common");
let constants = require("core.constants");
let runtime_constants = require("xrust.constants");
let uci_core = require("core.uci");

function as_string(value) {
    return value == null ? "" : "" + value;
}

function constant_value(name, fallback) {
    let value = constants[name];
    return value == null ? as_string(fallback) : as_string(value);
}

const CONFIG_NAME = getenv("FORKOP_CONFIG_NAME") || constant_value("FORKOP_CONFIG_NAME", "forkop");
const CONFIG_FILE = getenv("FORKOP_CONFIG_FILE") || "/etc/config/" + CONFIG_NAME;
const LIB_DIR = getenv("FORKOP_LIB") || "/usr/lib/forkop";
const HOT_RELOAD_UC = LIB_DIR + "/service/hot_reload.uc";
const BIN_PATH = getenv("FORKOP_BIN") || constant_value("FORKOP_BIN", "/usr/bin/forkop");
const SERVICE_INIT = getenv("FORKOP_SERVICE_INIT") || constant_value("FORKOP_SERVICE_INIT", "/etc/init.d/forkop");
const SERVICE_NAME = getenv("FORKOP_SERVICE_NAME") || constant_value("FORKOP_SERVICE_NAME", "forkop");
const STEERING_HELPER = "/usr/share/forkop/steering";
const LUCI_VIEW_DIR = getenv("FORKOP_LUCI_VIEW_DIR") || constant_value("FORKOP_LUCI_VIEW_DIR", "/www/luci-static/resources/view/forkop");
const LUCI_I18N_DOMAIN = getenv("FORKOP_LUCI_I18N_DOMAIN") || constant_value("FORKOP_LUCI_I18N_DOMAIN", "forkop");

const RUNTIME_STATE_DIR = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const SYSTEM_INFO_CACHE_FILE = constants.SYSTEM_INFO_CACHE_FILE;
const RELOAD_STATE_FILE = getenv("FORKOP_RELOAD_STATE_FILE") || RUNTIME_STATE_DIR + "/reload-state";
const RELOAD_STATE_SNAPSHOT_FILE = getenv("FORKOP_RELOAD_STATE_SNAPSHOT_FILE") || RUNTIME_STATE_DIR + "/reload-state.snapshot." + clock()[0] + "." + clock()[1];
const PENDING_RELOAD_FILE = getenv("FORKOP_PENDING_RELOAD_FILE") || RUNTIME_STATE_DIR + "/reload.pending";
const RELOAD_STOPPED_FILE = PENDING_RELOAD_FILE + ".stopped";
const LIST_UPDATE_RELOAD_FILE = getenv("FORKOP_LIST_UPDATE_RELOAD_FILE") || RUNTIME_STATE_DIR + "/list-update.reload";
const RULESET_REFRESH_AFTER_LIST_FILE = getenv("FORKOP_RULESET_REFRESH_AFTER_LIST_FILE") || RUNTIME_STATE_DIR + "/ruleset-refresh-after-list";
const POST_START_LATENCY_FILE = getenv("FORKOP_POST_START_LATENCY_FILE") || RUNTIME_STATE_DIR + "/post-start-latency.pending";
const START_FAILURE_FILE = getenv("FORKOP_START_FAILURE_FILE") || RUNTIME_STATE_DIR + "/start.failure";
const WATCHDOG_READY_FILE = getenv("FORKOP_WATCHDOG_READY_FILE") || RUNTIME_STATE_DIR + "/watchdog.ready";
const TRANSITION_RECOVERY_FILE = RUNTIME_STATE_DIR + "/transition-recovery.json";
const BACKUP_PENDING_DIR = (getenv("FORKOP_CONFIG_BACKUP_ROOT") || "/etc/forkop/backup-restore") + "/pending";
const RUNTIME_CONFIG_ERROR_FILE = getenv("FORKOP_RUNTIME_CONFIG_ERROR_FILE") || RUNTIME_STATE_DIR + "/config-error";
const SUBSCRIPTION_APPLY_ERROR_FILE = getenv("FORKOP_SUBSCRIPTION_APPLY_ERROR_FILE") || RUNTIME_STATE_DIR + "/subscription-apply-error.json";
const MANAGED_UPGRADE_SING_BOX_MARKER = getenv("FORKOP_MANAGED_UPGRADE_SING_BOX_MARKER") || "/tmp/forkop-managed-upgrade-sing-box";
const MANAGED_UPGRADE_SING_BOX_WAIT_SECONDS = int(getenv("FORKOP_MANAGED_UPGRADE_SING_BOX_WAIT_SECONDS") || "15");
const MANAGED_UPGRADE_SING_BOX_MARKER_MAX_AGE_SECONDS = int(getenv("FORKOP_MANAGED_UPGRADE_SING_BOX_MARKER_MAX_AGE_SECONDS") || "120");
const SERVICE_TRIGGER_SYNC_FILE = getenv("FORKOP_SERVICE_TRIGGER_SYNC_FILE") || RUNTIME_STATE_DIR + "/service-triggers.sync";
const SUBSCRIPTION_UPDATE_STATE_DIR = getenv("FORKOP_SUBSCRIPTION_UPDATE_STATE_DIR") || RUNTIME_STATE_DIR + "/subscription-update";
const SUBSCRIPTION_LINKS_DIR = getenv("FORKOP_SUBSCRIPTION_LINKS_DIR") || RUNTIME_STATE_DIR + "/subscription-links";
const SUBSCRIPTION_METADATA_DIR = getenv("FORKOP_SUBSCRIPTION_METADATA_DIR") || RUNTIME_STATE_DIR + "/subscription-metadata";
const OUTBOUND_METADATA_DIR = getenv("FORKOP_OUTBOUND_METADATA_DIR") || RUNTIME_STATE_DIR + "/outbound-metadata";
const SECTION_CACHE_DIR = getenv("FORKOP_SECTION_CACHE_DIR") || RUNTIME_STATE_DIR + "/section-cache";
const RULE_CONDITION_CACHE_DIR = getenv("FORKOP_RULE_CONDITION_CACHE_DIR") || RUNTIME_STATE_DIR + "/rule-condition-cache";
const RUNTIME_CACHE_FORMAT_FILE = getenv("FORKOP_RUNTIME_CACHE_FORMAT_FILE") || RUNTIME_STATE_DIR + "/cache-format";
const PERSISTENT_SUBSCRIPTION_CACHE_DIR = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR") || "/etc/forkop/subscription-cache";
const PERSISTENT_SUBSCRIPTION_CACHE_FORMAT_FILE = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_FORMAT_FILE") || PERSISTENT_SUBSCRIPTION_CACHE_DIR + "/cache-format";
const PERSISTENT_SUBSCRIPTION_CACHE_FORMAT = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_FORMAT") || "9";
const LIFECYCLE_UC = LIB_DIR + "/service/lifecycle.uc";
const SUBSCRIPTION_BOOTSTRAP_RETRY_PID_FILE = getenv("FORKOP_SUBSCRIPTION_BOOTSTRAP_RETRY_PID_FILE") || RUNTIME_STATE_DIR + "/subscription-bootstrap-retry.pid";
const DNS_FAILOVER_STATE_FILE = getenv("FORKOP_DNS_FAILOVER_STATE_FILE") || RUNTIME_STATE_DIR + "/dns-failover.json";
const DNS_FAILOVER_PID_FILE = getenv("FORKOP_DNS_FAILOVER_PID_FILE") || RUNTIME_STATE_DIR + "/dns-failover.pid";
const SUBSCRIPTION_UPDATE_LOCK_DIR = getenv("FORKOP_SUBSCRIPTION_UPDATE_LOCK_DIR") || RUNTIME_STATE_DIR + "/subscription-update.lock";
const RELOAD_LOCK_DIR = getenv("FORKOP_RELOAD_LOCK_DIR") || "/var/run/forkop.reload.lock";
const INTERNAL_CONFIG_TRIGGER_GUARD = getenv("FORKOP_INTERNAL_CONFIG_TRIGGER_GUARD") || "/var/run/forkop.internal-config-change";

const LIST_UPDATE_CRON_MARKER = getenv("FORKOP_LIST_UPDATE_CRON_MARKER") || "# forkop-list-update";
const SUBSCRIPTION_UPDATE_CRON_MARKER = getenv("FORKOP_SUBSCRIPTION_UPDATE_CRON_MARKER") || "# forkop-subscription-update";
const COMPONENT_UPDATE_CHECK_CRON_MARKER = getenv("FORKOP_COMPONENT_UPDATE_CHECK_CRON_MARKER") || "# forkop-component-update-check";
const RELOAD_STATE_FORMAT = int(getenv("FORKOP_RELOAD_STATE_FORMAT") || "1");
const RUNTIME_CACHE_FORMAT = int(getenv("FORKOP_RUNTIME_CACHE_FORMAT") || "10");
const RUNTIME_STABLE_MIN_AGE = int(getenv("FORKOP_RUNTIME_STABLE_MIN_AGE") || "2");
const SING_BOX_START_STABLE_MIN_AGE = int(getenv("FORKOP_SING_BOX_START_STABLE_MIN_AGE") || "8");
const SING_BOX_START_VERIFY_TIMEOUT = int(getenv("FORKOP_SING_BOX_START_VERIFY_TIMEOUT") || "10");
const NFT_POPULATE_ENABLED_DEFAULT = int(getenv("FORKOP_NFT_POPULATE_ENABLED") || "1");

let permanent_start_failure = false;

const TMP_SING_BOX_FOLDER = getenv("TMP_SING_BOX_FOLDER") || constant_value("TMP_SING_BOX_FOLDER", "/tmp/xrust");
const TMP_RULESET_FOLDER = getenv("TMP_RULESET_FOLDER") || constant_value("TMP_RULESET_FOLDER", TMP_SING_BOX_FOLDER + "/rulesets");
const TMP_SUBSCRIPTION_FOLDER = getenv("TMP_SUBSCRIPTION_FOLDER") || constant_value("TMP_SUBSCRIPTION_FOLDER", TMP_SING_BOX_FOLDER + "/subscriptions");

const RT_TABLE_NAME = constant_value("RT_TABLE_NAME", "forkop");
const NFT_TABLE_NAME = constant_value("NFT_TABLE_NAME", "ForkopTable");
const NFT_LOCALV4_SET_NAME = constant_value("NFT_LOCALV4_SET_NAME", "localv4");
const NFT_LOCALV6_SET_NAME = constant_value("NFT_LOCALV6_SET_NAME", "localv6");
const NFT_COMMON_SET_NAME = constant_value("NFT_COMMON_SET_NAME", "forkop_subnets");
const NFT_COMMON6_SET_NAME = constant_value("NFT_COMMON6_SET_NAME", "forkop_subnets6");
const NFT_PORT_SET_NAME = constant_value("NFT_PORT_SET_NAME", "forkop_ports");
const NFT_IP_PORT_SET_NAME = constant_value("NFT_IP_PORT_SET_NAME", "forkop_ip_ports");
const NFT_IP_PORT6_SET_NAME = constant_value("NFT_IP_PORT6_SET_NAME", "forkop_ip6_ports");
const NFT_INTERFACE_SET_NAME = constant_value("NFT_INTERFACE_SET_NAME", "forkop_interfaces");
const NFT_FAKEIP_MARK = constant_value("NFT_FAKEIP_MARK", "0x04000000");
const NFT_OUTBOUND_MARK = constant_value("NFT_OUTBOUND_MARK", "0x08000000");

const SB_FAKEIP_INET4_RANGE = constant_value("SB_FAKEIP_INET4_RANGE", "198.18.0.0/15");
const SB_FAKEIP_INET6_RANGE = constant_value("SB_FAKEIP_INET6_RANGE", "2001:2::/112");
const SB_TPROXY_INBOUND6_ADDRESS = constant_value("SB_TPROXY_INBOUND6_ADDRESS", "::1");
const SB_TPROXY_INBOUND_PORT = constant_value("SB_TPROXY_INBOUND_PORT", "1602");
const SB_SERVICE_MIXED_INBOUND_ADDRESS = constant_value("SB_SERVICE_MIXED_INBOUND_ADDRESS", "127.0.0.1");
const SB_SERVICE_MIXED_INBOUND_PORT = constant_value("SB_SERVICE_MIXED_INBOUND_PORT", "4534");

const DNS_APPLY_UC = LIB_DIR + "/dns/apply.uc";
const VALIDATOR_UC = LIB_DIR + "/config/validator.uc";
const NFT_UC = LIB_DIR + "/nft/apply.uc";
const SINGBOX_UC = LIB_DIR + "/xrust/runtime.uc";
const PRIORITY_UC = LIB_DIR + "/xrust/priority.uc";
const DNS_FAILOVER_UC = LIB_DIR + "/xrust/dns_failover.uc";
const SUBSCRIPTION_CACHE_UC = LIB_DIR + "/subscription/cache.uc";
const RULESET_CACHE_UC = LIB_DIR + "/xrust/ruleset_cache.uc";
const RULESET_GUARD = (getenv("FORKOP_RULESET_RUNTIME_CACHE_DIR") || "/tmp/xrust/ruleset-cache") + "/guard.json";
const COLD_LIST_NFT = RUNTIME_STATE_DIR + "/cold-lists.nft";
let projection_pending = false;
let cold_ruleset_guard = "";
const UPDATES_UC = LIB_DIR + "/components/updates.uc";
const STATE_UC = LIB_DIR + "/service/state.uc";
const RELOAD_UC = LIB_DIR + "/service/reload.uc";
const UI_UC = LIB_DIR + "/service/ui.uc";
const DIAGNOSTICS_UC = LIB_DIR + "/diagnostics/runtime.uc";
const AUTOMATIC_LATENCY_PENDING_FILE = getenv("FORKOP_AUTOMATIC_LATENCY_PENDING_FILE") || "/etc/forkop/automatic-latency-test.pending";
const PACKAGES_UC = LIB_DIR + "/core/packages.uc";

let start_subscription_update_lock_held = false;
let backup_lock_owner = "";
let subscription_caches_prepared = getenv("FORKOP_SUBSCRIPTION_CACHES_PREPARED") || "0";
let subscription_runtime_no_refresh = getenv("FORKOP_SUBSCRIPTION_RUNTIME_NO_REFRESH") || "0";
let subscription_deferred_sections = "";
let nft_populate_enabled = NFT_POPULATE_ENABLED_DEFAULT;
let nft_candidate_batch_file = "";
let list_change_rollback_dir = "";
let rule_condition_cache_enabled = 0;
let startup_config_fingerprint = "";

function shell_quote(value) {
    return "'" + replace(as_string(value), /'/g, "'\\''") + "'";
}

function command_from_args(args) {
    let parts = [];
    for (let arg in args)
        push(parts, shell_quote(arg));
    return join(" ", parts);
}

function normalize_status(status) {
    status = int(status);
    return status > 255 ? int(status / 256) : status;
}

function command_status(command) {
    return normalize_status(system(command));
}

function command_capture(command) {
    let pipe = fs.popen(command, "r");
    if (!pipe)
        return { status: 1, output: "" };

    let data = pipe.read("all");
    let status = normalize_status(pipe.close());
    return { status, output: data == null ? "" : as_string(data) };
}

function command_output(command) {
    let result = command_capture(command);
    return result.status == 0 ? result.output : "";
}

function read_json_file(path) {
    let data = fs.readfile(as_string(path));
    if (data == null)
        return null;

    try {
        return json(data);
    }
    catch (e) {
        return null;
    }
}

function command_success(command) {
    return command_status(command + " >/dev/null 2>&1") == 0;
}

function command_status_from_args(args) {
    return command_status(command_from_args(args));
}

function command_output_from_args(args) {
    return command_output(command_from_args(args) + " 2>/dev/null");
}

function command_success_from_args(args) {
    return command_status(command_from_args(args) + " >/dev/null 2>&1") == 0;
}

function external_config_fingerprint(path) {
    return uci_core.committed_config_fingerprint(path || CONFIG_FILE) ?? "";
}

function trim(value) {
    return replace(as_string(value), /^[ \t\r\n]+|[ \t\r\n]+$/g, "");
}

function owner_pid() {
    // fs.popen() spawns an intermediate shell, so querying $PPID from that
    // shell records a PID which exits immediately.  A tracked reload can run
    // longer than the stale-job grace period and LuCI would then expose Start
    // while the reload is still changing the runtime.
    let stat = as_string(fs.readfile("/proc/self/stat"));
    let separator = index(stat, " ");
    let pid = separator > 0 ? substr(stat, 0, separator) : "";
    return match(pid, /^[0-9]+$/) != null ? pid : "0";
}

function bool_text(value) {
    value = lc(as_string(value));
    return value == "1" || value == "true" || value == "yes" || value == "on";
}

function object_or_empty(value) {
    return type(value) == "object" ? value : {};
}

function array_or_empty(value) {
    return type(value) == "array" ? value : [];
}

function string_array_contains(values, needle) {
    needle = as_string(needle);
    if (needle == "")
        return false;

    for (let item in array_or_empty(values))
        if (as_string(item) == needle)
            return true;

    return false;
}

function write_file(path, value) {
    return fs.writefile(as_string(path), as_string(value));
}

function remove_file(path) {
    return fs.unlink(as_string(path)) || true;
}

function ensure_dir(path) {
    path = as_string(path);
    return path == "" || fs.mkdir(path, 0755) || fs.stat(path) != null;
}

function log_message(message, level) {
    level = as_string(level || "info");
    command_success_from_args([ "logger", "-t", SERVICE_NAME, "[" + level + "] " + as_string(message) ]);
}

function lifecycle_env() {
    let result = {
        FORKOP_CONFIG_NAME: CONFIG_NAME,
        FORKOP_LIB: LIB_DIR,
        FORKOP_BIN: BIN_PATH,
        FORKOP_SERVICE_INIT: SERVICE_INIT,
        FORKOP_RUNTIME_STATE_DIR: RUNTIME_STATE_DIR,
        FORKOP_SYSTEM_INFO_CACHE_FILE: SYSTEM_INFO_CACHE_FILE,
        FORKOP_SUBSCRIPTION_UPDATE_STATE_DIR: SUBSCRIPTION_UPDATE_STATE_DIR,
        FORKOP_SUBSCRIPTION_LINKS_DIR: SUBSCRIPTION_LINKS_DIR,
        FORKOP_SUBSCRIPTION_METADATA_DIR: SUBSCRIPTION_METADATA_DIR,
        FORKOP_OUTBOUND_METADATA_DIR: OUTBOUND_METADATA_DIR,
        FORKOP_SECTION_CACHE_DIR: SECTION_CACHE_DIR,
        FORKOP_RULE_CONDITION_CACHE_DIR: RULE_CONDITION_CACHE_DIR,
        FORKOP_RUNTIME_CACHE_FORMAT_FILE: RUNTIME_CACHE_FORMAT_FILE,
        FORKOP_RUNTIME_CACHE_FORMAT: as_string(RUNTIME_CACHE_FORMAT),
        FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR: PERSISTENT_SUBSCRIPTION_CACHE_DIR,
        FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_FORMAT_FILE: PERSISTENT_SUBSCRIPTION_CACHE_FORMAT_FILE,
        FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_FORMAT: PERSISTENT_SUBSCRIPTION_CACHE_FORMAT,
        FORKOP_SUBSCRIPTION_BOOTSTRAP_RETRY_PID_FILE: SUBSCRIPTION_BOOTSTRAP_RETRY_PID_FILE,
        FORKOP_DNS_FAILOVER_STATE_FILE: DNS_FAILOVER_STATE_FILE,
        FORKOP_DNS_FAILOVER_PID_FILE: DNS_FAILOVER_PID_FILE,
        FORKOP_SUBSCRIPTION_UPDATE_LOCK_DIR: SUBSCRIPTION_UPDATE_LOCK_DIR,
        FORKOP_PENDING_RELOAD_FILE: PENDING_RELOAD_FILE,
        FORKOP_RELOAD_LOCK_DIR: RELOAD_LOCK_DIR,
        FORKOP_NFT_BATCH_FILE: nft_candidate_batch_file,
        FORKOP_RULESET_GUARD_FILE: cold_ruleset_guard,
        FORKOP_NFT_CANDIDATE_FAIL_PHASE: getenv("FORKOP_NFT_CANDIDATE_FAIL_PHASE") || "",
        FORKOP_SINGBOX_CONFIG_FAIL_PHASE: getenv("FORKOP_SINGBOX_CONFIG_FAIL_PHASE") || "",
        // Test-only bounded readiness fault injection is forwarded to the
        // state module. Empty in production, where its normal timeout stays
        // unchanged.
        FORKOP_SING_BOX_RELOAD_PID_TIMEOUT: getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "",
        TMP_SING_BOX_FOLDER: TMP_SING_BOX_FOLDER,
        TMP_RULESET_FOLDER: TMP_RULESET_FOLDER,
        TMP_SUBSCRIPTION_FOLDER: TMP_SUBSCRIPTION_FOLDER,
        SB_SERVICE_MIXED_INBOUND_ADDRESS: SB_SERVICE_MIXED_INBOUND_ADDRESS,
        SB_SERVICE_MIXED_INBOUND_PORT: SB_SERVICE_MIXED_INBOUND_PORT,
        FORKOP_RULE_CONDITION_CACHE_ENABLED: as_string(rule_condition_cache_enabled)
    };

    return result;
}

function command_env(assignments) {
    let parts = [];
    for (let name, value in assignments)
        push(parts, as_string(name) + "=" + shell_quote(value));
    return join(" ", parts);
}

function module_args(module_path, args) {
    let result = [ "ucode", "-L", LIB_DIR, module_path ];
    for (let arg in (type(args) == "array" ? args : []))
        push(result, arg);
    return result;
}

function module_command(module_path, args) {
    return command_env(lifecycle_env()) + " " + command_from_args(module_args(module_path, args));
}

function module_capture(module_path, args) {
    return command_capture(module_command(module_path, args));
}

function module_status(module_path, args) {
    return command_status(module_command(module_path, args));
}

function module_status_with_env(module_path, args, additions) {
    return command_status(command_env(lifecycle_env()) + " " + command_env(additions) + " " + command_from_args(module_args(module_path, args)));
}

function module_success(module_path, args) {
    return module_status(module_path, args) == 0;
}

function validation_failure_message(result) {
    for (let line in split(as_string(result.output), "\n")) {
        line = trim(line);
        if (line != "")
            return line;
    }

    return "The configuration could not be validated. Aborted.";
}

function mark_pending_reload(reason) {
    return module_success(STATE_UC, [ "mark-pending-reload", PENDING_RELOAD_FILE, reason ]);
}

function pending_reload_log_context(reason) {
    reason = as_string(reason);
    if (reason == "config_changed_during_reload")
        return "current reload";
    return "startup";
}

function mark_pending_reload_if_config_changed(initial_fingerprint, reason) {
    initial_fingerprint = as_string(initial_fingerprint);
    if (initial_fingerprint == "")
        return false;

    let current_fingerprint = external_config_fingerprint();
    if (current_fingerprint == "" || current_fingerprint == initial_fingerprint)
        return false;

    let context = pending_reload_log_context(reason);
    if (mark_pending_reload(reason)) {
        log_message("Configuration changed during " + context + "; queued reload after " + context + " completes", "info");
        return true;
    }

    log_message("Configuration changed during " + context + ", but pending reload could not be queued", "warn");
    return false;
}

function module_output(module_path, args) {
    let result = module_capture(module_path, args);
    return result.status == 0 ? result.output : "";
}

// A manual tag contains a row number. Match its private link in the
// applied section cache before and after the restart. Never serialize
// credentials into a selector snapshot or a Clash API request.
function manual_selector_links(section) {
    if (!match(as_string(section), /^[A-Za-z0-9_][A-Za-z0-9_-]{0,127}$/))
        return {};
    let links = read_json_file(SECTION_CACHE_DIR + "/" + section + ".json")?.links;
    let result = {}, rulesets = require("xrust.rulesets");
    for (let tag, link in object_or_empty(links)) {
        let parts = match(tag, /^(.+)-[0-9]+-out$/);
        if (parts && parts[1] == section && type(link) == "string" && link != "") {
            let key = rulesets.hash12(link);
            result[key] = result[key] == null ? tag : "";
        }
    }
    return result;
}

// The new Priority worker can already have failed over by the time the
// snapshot is restored. Only restore the parent's choice of group.
function priority_selector(tag, proxies) {
    let parts = match(tag, /^([A-Za-z0-9_][A-Za-z0-9_-]{0,127})-priority-[A-Za-z0-9_]+-out$/);
    return parts && string_array_contains(proxies[parts[1] + "-out"]?.all, tag);
}

function selector_state_from_proxies_payload(payload) {
    let result = {};
    let proxies = object_or_empty(object_or_empty(payload).proxies);

    for (let tag, proxy in proxies) {
        proxy = object_or_empty(proxy);
        let proxy_type = lc(as_string(proxy.type || ""));
        let selected = as_string(proxy.now || "");

        if (proxy_type != "selector" || priority_selector(tag, proxies) || !string_array_contains(proxy.all, selected))
            continue;
        let parts = match(selected, /^([A-Za-z0-9_][A-Za-z0-9_-]{0,127})-[0-9]+-out$/);
        if (parts && tag == parts[1] + "-out") {
            for (let key, member in manual_selector_links(parts[1]))
                if (member == selected)
                    result[tag] = { section: parts[1], key };
        }
        else
            result[tag] = selected;
    }

    return result;
}

function selector_restore_pairs(snapshot, payload) {
    let result = [];
    snapshot = object_or_empty(snapshot);
    let proxies = object_or_empty(object_or_empty(payload).proxies);

    for (let group, selected in snapshot) {
        group = as_string(group);
        if (priority_selector(group, proxies))
            continue;
        if (type(selected) == "object")
            selected = as_string(manual_selector_links(selected.section)[selected.key]);
        else {
            selected = as_string(selected);
            // Legacy position-only snapshots cannot identify a manual link.
            let parts = match(selected, /^([A-Za-z0-9_][A-Za-z0-9_-]{0,127})-[0-9]+-out$/);
            if (parts && group == parts[1] + "-out")
                continue;
        }

        if (group == "" || selected == "")
            continue;

        let proxy = object_or_empty(proxies[group]);
        if (lc(as_string(proxy.type || "")) != "selector")
            continue;
        if (!string_array_contains(proxy.all, selected))
            continue;
        if (as_string(proxy.now || "") == selected)
            continue;

        push(result, { group, proxy: selected });
    }

    return result;
}

function clash_api_json(action, arg1, arg2, arg3) {
    let result = module_capture(DIAGNOSTICS_UC, [
        "clash-api",
        action,
        as_string(arg1 || ""),
        as_string(arg2 || ""),
        as_string(arg3 || "")
    ]);
    if (result.status != 0)
        return null;

    try {
        return json(result.output);
    }
    catch (e) {
        return null;
    }
}

function capture_selector_state(groups) {
    let payload = clash_api_json("get_proxies");
    if (type(payload?.proxies) != "object")
        return null;
    let choices = selector_state_from_proxies_payload(payload);
    if (groups != null)
        for (let parent in keys(choices))
            groups[parent] = filter(payload.proxies[parent].all, tag =>
                index(tag, "-priority-") >= 0 || index(tag, "-urltest-") >= 0);
    return choices;
}

function restore_selector_state(snapshot) {
    if (type(snapshot) != "object")
        return 1;
    if (!length(snapshot))
        return 0;
    for (let attempt = 0; attempt < 2; attempt++) {
        if (attempt)
            sleep(250);
        let payload = clash_api_json("get_proxies");
        if (type(payload?.proxies) != "object")
            continue;
        let ok = true;
        for (let pair in selector_restore_pairs(snapshot, payload))
            if (!module_success(DIAGNOSTICS_UC, [ "clash-api", "set_group_proxy", pair.group, pair.proxy, "" ]))
                ok = false;
        if (ok)
            return 0;
    }
    log_message("Could not restore the previous server selection through the Clash API", "error");
    return 1;
}

function save_selector_state(path, mode) {
    let groups = mode == "probe" || mode == "subscription" ? {} : null;
    let snapshot = capture_selector_state(groups);
    if (snapshot == null || (mode == "subscription" && !require("subscription.priority_omissions").matches(snapshot)))
        return 1;
    if (groups != null && common.write_private_json_file(path + ".groups", groups) == null)
        return 1;
    return common.write_private_file(path, sprintf("%J", snapshot)) != null ? 0 : 1;
}

function restore_saved_selector_state(path) {
    return restore_selector_state(read_json_file(path));
}

function module_background(module_path, args) {
    return command_status(module_command(module_path, args) + " >/dev/null 2>&1 1000>&- &") == 0;
}

function config_get(path, fallback) {
    path = as_string(path);
    if (!uci_core.exists(path))
        return as_string(fallback);
    return trim(uci_core.get(path));
}

function schedule_automatic_latency_after_runtime() {
    if (fs.stat(PENDING_RELOAD_FILE) != null) {
        log_message("Automatic latency test is deferred until the pending Forkop reload completes", "info");
        return false;
    }

    let config_path = config_get(CONFIG_NAME + ".settings.config_path", "");
    let proxy_signature = trim(module_output(DIAGNOSTICS_UC, [
        "proxy-outbounds-signature", config_path
    ]));
    if (proxy_signature == "") {
        log_message("Automatic latency test was not scheduled because no testable proxy outbounds were found", "info");
        return false;
    }
    if (!module_success(UPDATES_UC, [ "schedule-automatic-latency-test", proxy_signature ])) {
        log_message("Automatic latency test could not be scheduled", "warn");
        return false;
    }

    module_background(DIAGNOSTICS_UC, [ "automatic-latency-test", "resume" ]);
    return true;
}

// Only retire the old notification after the matching configuration succeeded.
// The runtime lock serializes this with subscription_record_result().
function retire_subscription_error(initial_fingerprint) {
    let error = read_json_file(SUBSCRIPTION_APPLY_ERROR_FILE);
    if (!error || !initial_fingerprint || initial_fingerprint != external_config_fingerprint())
        return;
    if (!require("config.connections").subscription_scope_exists(error.section, error.source_key))
        remove_file(SUBSCRIPTION_APPLY_ERROR_FILE);
}

function finish_reload_status(status, initial_fingerprint, schedule_latency) {
    status = int(status || 0);
    if (status == 0) {
        retire_subscription_error(initial_fingerprint);
        mark_pending_reload_if_config_changed(initial_fingerprint, "config_changed_during_reload");
        if (schedule_latency || fs.stat(POST_START_LATENCY_FILE) != null) {
            remove_file(POST_START_LATENCY_FILE);
            schedule_automatic_latency_after_runtime();
        }
    }
    return status;
}

function config_set(path, value) {
    return uci_core.set(path, value);
}

function file_md5(path) {
    path = as_string(path);
    if (path == "" || fs.stat(path) == null)
        return "";

    let output = command_output("md5sum " + shell_quote(path) + " 2>/dev/null");
    let fields = split(trim(output), /[ \t\r\n]+/);
    return length(fields) > 0 ? as_string(fields[0]) : "";
}

function current_config_hash() {
    return file_md5(CONFIG_FILE);
}

function mark_internal_config_guard() {
    let hash = current_config_hash();
    if (hash == "") {
        fs.unlink(INTERNAL_CONFIG_TRIGGER_GUARD);
        return;
    }

    let stamp = clock();
    let tmp_path = INTERNAL_CONFIG_TRIGGER_GUARD + "." + stamp[0] + "." + stamp[1];
    fs.writefile(tmp_path, as_string(stamp[0]) + "\n" + hash + "\n");
    if (!fs.rename(tmp_path, INTERNAL_CONFIG_TRIGGER_GUARD))
        fs.unlink(tmp_path);
}

function config_commit() {
    if (!uci_core.commit(CONFIG_NAME))
        return 1;
    mark_internal_config_guard();
    return 0;
}

function mark_runtime_stopped_clean() {
    if (!config_set(CONFIG_NAME + ".settings.shutdown_correctly", "1"))
        return 1;
    let status = config_commit();
    if (status == 0)
        module_success(STATE_UC, [ "clear-reload-state", RELOAD_STATE_FILE, RELOAD_STATE_SNAPSHOT_FILE ]);
    return status;
}

function setting_bool(name, fallback) {
    let value = config_get(CONFIG_NAME + ".settings." + as_string(name), fallback ? "1" : "0");
    return bool_text(value);
}

function clear_start_failure() {
    remove_file(START_FAILURE_FILE);
}

function mark_start_failure(reason) {
    return fs.writefile(START_FAILURE_FILE, as_string(reason || "permanent_start_failure") + "\n") != null;
}

function set_runtime_config_error(message) {
    fs.writefile(RUNTIME_CONFIG_ERROR_FILE, as_string(message) + "\n");
}

function clear_runtime_config_error() {
    remove_file(RUNTIME_CONFIG_ERROR_FILE);
}

function dns_apply_status(args) {
    return module_status(DNS_APPLY_UC, args);
}

function dns_apply_success(args) {
    return dns_apply_status(args) == 0;
}

function dnsmasq_configure(force) {
    let args = [ "configure" ];
    if (force)
        push(args, "force");
    return dns_apply_status(args);
}

function dnsmasq_restore(force) {
    let args = [ "restore" ];
    if (force)
        push(args, "force");
    return dns_apply_status(args);
}

function dnsmasq_restore_fail_safe() {
    return dns_apply_status([ "failsafe-restore" ]);
}

function dnsmasq_has_forkop_managed_state() {
    return dns_apply_success([ "has-managed-state" ]);
}

function validate_start_config() {
    if (!constants.FORKOP_LITE && module_status(LIB_DIR + "/service/proxy_transport.uc", [ "prepare" ]) != 0) {
        log_message("Cannot protect Connection transport from zapret; runtime apply refused", "fatal");
        return 1;
    }
    let status = module_status(VALIDATOR_UC, [ "check-requirements" ]);
    if (status != 0)
        return status;

    let validation = module_capture(VALIDATOR_UC, [ "validate-runtime" ]);
    if (validation.status != 0) {
        log_message("Forkop configuration is invalid: " + validation_failure_message(validation), "fatal");
        return validation.status;
    }

    return 0;
}

function acquire_start_subscription_update_lock() {
    if (backup_lock_owner != "")
        return holds_backup_lock(SUBSCRIPTION_UPDATE_LOCK_DIR, backup_lock_owner);

    if (module_success(STATE_UC, [ "acquire-runtime-dir-lock-wait", SUBSCRIPTION_UPDATE_LOCK_DIR, owner_pid(), "300" ])) {
        start_subscription_update_lock_held = true;
        return true;
    }

    log_message("Subscription update is already running during startup. Aborted.", "fatal");
    return false;
}

function release_start_subscription_update_lock() {
    if (!start_subscription_update_lock_held)
        return;

    module_success(STATE_UC, [ "release-runtime-dir-lock", SUBSCRIPTION_UPDATE_LOCK_DIR ]);
    start_subscription_update_lock_held = false;
}

function nft_rebuild_runtime() {
    return module_status(NFT_UC, [
        "nft-rebuild-runtime-from-uci",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_LOCALV4_SET_NAME,
        NFT_COMMON_SET_NAME,
        NFT_PORT_SET_NAME,
        NFT_IP_PORT_SET_NAME,
        NFT_INTERFACE_SET_NAME,
        NFT_FAKEIP_MARK,
        NFT_OUTBOUND_MARK,
        SB_FAKEIP_INET4_RANGE,
        SB_TPROXY_INBOUND_PORT,
        NFT_LOCALV6_SET_NAME,
        NFT_COMMON6_SET_NAME,
        NFT_IP_PORT6_SET_NAME,
        SB_FAKEIP_INET6_RANGE,
        SB_TPROXY_INBOUND6_ADDRESS
    ]);
}

function nft_candidate_begin() {
    nft_candidate_batch_file = trim(command_output_from_args([ "mktemp" ]));
    if (nft_candidate_batch_file == "") {
        log_message("Failed to create nft candidate batch: mktemp returned no path", "fatal");
        return false;
    }
    if (common.write_private_file(nft_candidate_batch_file, "# Forkop nft candidate\n") != null)
        return true;
    remove_file(nft_candidate_batch_file);
    nft_candidate_batch_file = "";
    log_message("Failed to write the nft candidate batch", "fatal");
    return false;
}

function nft_candidate_validate() {
    return nft_candidate_batch_file != "" && module_success(NFT_UC, [
        "nft-validate-candidate-batch",
        nft_candidate_batch_file
    ]);
}

function nft_candidate_finish(commit, validated) {
    let path = nft_candidate_batch_file;
    nft_candidate_batch_file = "";
    if (path == "")
        return !commit;
    let status = !commit || module_success(NFT_UC, [
        validated ? "nft-commit-candidate-batch" : "nft-apply-candidate-batch",
        path,
        NFT_TABLE_NAME
    ]);
    remove_file(path);
    return status;
}

function nft_populate_runtime_sets() {
    return module_status(NFT_UC, [
        "nft-populate-runtime-sets-from-uci",
        as_string(nft_populate_enabled),
        subscription_deferred_sections,
        NFT_TABLE_NAME,
        NFT_COMMON_SET_NAME,
        NFT_PORT_SET_NAME,
        NFT_IP_PORT_SET_NAME,
        NFT_INTERFACE_SET_NAME,
        NFT_LOCALV4_SET_NAME,
        NFT_FAKEIP_MARK,
        NFT_COMMON6_SET_NAME,
        NFT_IP_PORT6_SET_NAME,
        NFT_LOCALV6_SET_NAME
    ]);
}

function applied_xrust_config_path(fallback) {
    return split(as_string(fs.readfile(xrust.APPLIED_CONFIG_PATH_FILE) || ""), "\n")[0] || fallback;
}

function singbox_init_config(list_materialization_prepared) {
    let result = command_capture(command_env({
        FORKOP_RULESET_COLD_START: "1",
        FORKOP_RULESET_PROJECTION_PENDING: projection_pending ? "1" : "0",
        FORKOP_LIST_MATERIALIZATION_PREPARED: list_materialization_prepared ? "1" : "0"
    }) + " " + module_command(SINGBOX_UC, [
        "init-config",
        "0",
        subscription_caches_prepared,
        subscription_runtime_no_refresh,
        subscription_deferred_sections
    ]));
    if (result.status == 0) {
        subscription_deferred_sections = trim(result.output);
        subscription_caches_prepared = "1";
    }
    return result.status;
}

function singbox_prepare_config_stage(stage_path, list_materialization_prepared) {
    let result = command_capture(command_env({
        FORKOP_LIST_MATERIALIZATION_PREPARED: list_materialization_prepared ? "1" : "0"
    }) + " " + module_command(SINGBOX_UC, [
        "prepare-config-stage",
        "0",
        subscription_caches_prepared,
        subscription_runtime_no_refresh,
        subscription_deferred_sections,
        stage_path
    ]));
    if (result.status == 0) {
        subscription_deferred_sections = trim(result.output);
        subscription_caches_prepared = "1";
    }
    return result.status;
}

function discard_singbox_config_stage(stage_path) {
    if (as_string(stage_path) != "")
        module_success(SINGBOX_UC, [ "discard-config-stage", stage_path ]);
}

let reload_core_transaction = null;

function finish_reload_section_cache(restore) {
    let cache = reload_core_transaction?.section_cache;
    if (!cache)
        return true;
    if (!module_success(SINGBOX_UC, [ "finish-section-cache", cache, restore ? "restore" : "commit" ])) {
        log_message("Section cache recovery files retained at " + cache, "error");
        return false;
    }
    reload_core_transaction.section_cache = "";
    return true;
}

function restore_reload_config(backup_path) {
    let txn = reload_core_transaction;
    if (txn == null)
        return module_success(SINGBOX_UC, [ "restore-config-stage", backup_path ]);
    if (txn.previous_path == txn.path)
        return !txn.published || module_success(SINGBOX_UC, [ "restore-config-stage", backup_path, txn.previous_path ]);

    // Moving to a different path never replaces the applied file. Put procd
    // back on that file and restore the previous contents of the destination.
    if (!module_success(SINGBOX_UC, [ "set-service-config-path", txn.previous_path ]))
        return false;
    if (!txn.published)
        return true;
    let destination_backup = backup_path + ".destination";
    if (fs.stat(destination_backup) != null)
        return module_success(SINGBOX_UC, [ "restore-config-stage", destination_backup, txn.path ]);
    return fs.unlink(txn.path) || fs.stat(txn.path) == null;
}

function restore_guarded_singbox_runtime(backup_path, guard_active) {
    // The service may monitor config.json for changes. Ensure that no
    // managed runtime can observe the restored file before we publish it.
    if (as_string(backup_path) == "" || module_status(STATE_UC, [
        "stop-managed-sing-box-runtime",
        as_string(getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15")
    ]) != 0 || !restore_reload_config(backup_path))
        return false;

    if (module_status(STATE_UC, [
        "start-managed-sing-box-runtime",
        as_string(getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15")
    ]) != 0)
        return false;

    if (module_status(STATE_UC, [
        "wait-forkop-stable-start",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK,
        as_string(SING_BOX_START_STABLE_MIN_AGE),
        as_string(SING_BOX_START_VERIFY_TIMEOUT)
    ]) != 0)
        return false;

    return !guard_active || module_success(NFT_UC, [
        "remove-transition-guard",
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK
    ]);
}

function refresh_cron() {
    return module_status(UPDATES_UC, [
        "refresh-cron-from-uci",
        BIN_PATH,
        LIST_UPDATE_CRON_MARKER,
        SUBSCRIPTION_UPDATE_CRON_MARKER,
        COMPONENT_UPDATE_CHECK_CRON_MARKER
    ]);
}

function remove_cron_jobs() {
    return module_status(UPDATES_UC, [
        "remove-cron-jobs",
        LIST_UPDATE_CRON_MARKER,
        SUBSCRIPTION_UPDATE_CRON_MARKER,
        COMPONENT_UPDATE_CHECK_CRON_MARKER
    ]);
}

function prepare_subscription_caches(mode) {
    let result = module_capture(SUBSCRIPTION_CACHE_UC, [
        "prepare-caches",
        mode,
        subscription_caches_prepared,
        subscription_runtime_no_refresh
    ]);
    if (result.status == 0) {
        subscription_deferred_sections = trim(result.output);
        subscription_caches_prepared = "1";
    }
    return result.status;
}

function start_sing_box_and_wait() {
    if (module_status(STATE_UC, [
        "start-managed-sing-box-runtime",
        getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15"
    ]) != 0)
        return 1;

    return module_status(STATE_UC, [
        "wait-forkop-stable-start",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK,
        as_string(SING_BOX_START_STABLE_MIN_AGE),
        as_string(SING_BOX_START_VERIFY_TIMEOUT)
    ]);
}

function start_phase_failed(phase, status) {
    if (status != 0)
        log_message("Startup phase '" + phase + "' failed with exit status " + as_string(status), "fatal");
    return status;
}

// A missing SRS can be independent of the projected list cache. Cover its
// scope before network preparation and until the final atomic replacement.
function guard_cold_lists() {
    if (!nft_candidate_begin())
        return 1;
    let guarded = module_status(NFT_UC, [ "guard-cold-lists", NFT_TABLE_NAME ]);
    nft_candidate_finish(false);
    return guarded;
}

// The reload lock owns this preparation runtime. It is the same procd service
// as the final runtime, and cannot authorize a second or foreign process.
function prepare_lists_for_cold_start() {
    let proxy = trim(module_capture(SINGBOX_UC, [ "service-proxy-address", "lists" ]).output);
    let stage = RUNTIME_STATE_DIR + "/list-bootstrap.config." + owner_pid();
    let backup = stage + ".previous";
    let config_path = config_get(CONFIG_NAME + ".settings.config_path", "");
    let had_config = fs.stat(config_path) != null;
    let managed = false;
    let status = 0;
    if (proxy != "") {
        status = module_status(SINGBOX_UC, [ "configure-service" ]);
        // Config checks also run Xrust briefly. Preserve the existing
        // no-runtime-during-check rule, then publish only after proven exit.
        // PID reuse, extra processes and ambiguous owners fail closed.
        if (status == 0)
            status = module_status(STATE_UC, [ "stop-managed-sing-box-runtime", "15" ]);
        if (status == 0)
            status = module_status_with_env(SINGBOX_UC, [
                "prepare-config-stage", "0", subscription_caches_prepared,
                subscription_runtime_no_refresh, subscription_deferred_sections, stage
            ], { FORKOP_LIFECYCLE_LIST_BOOTSTRAP: "1" });
        if (status == 0)
            status = module_status(SINGBOX_UC, [ "validate-config-stage", stage ]);
        if (status == 0)
            status = module_status_with_env(SINGBOX_UC, [ "commit-config-stage", stage, backup ],
                { FORKOP_LIFECYCLE_LIST_BOOTSTRAP: "1" });
        if (status == 0) {
            managed = true;
            status = module_status(STATE_UC, [ "start-managed-sing-box-runtime", "15" ]);
        }
        if (status == 0)
            status = module_status(STATE_UC, [
                "wait-managed-sing-box-config-listeners", config_path, "15"
            ]);
    }
    // Install capture before waiting for a missing remote projection's
    // network retries. Keep any bootstrap proxy for other required sources.
    if (status == 0) {
        remove_file(COLD_LIST_NFT);
        projection_pending = module_status_with_env(UPDATES_UC, [ "prepare-guarded-list-nft" ], {
            FORKOP_PREPARED_LIST_NFT_FILE: COLD_LIST_NFT
        }) == 0 && fs.stat(COLD_LIST_NFT)?.type == "file";
        if (!projection_pending)
            status = module_status_with_env(UPDATES_UC, [ "list-update" ], {
                FORKOP_LIST_UPDATE_PREPARE_ONLY: "1",
                FORKOP_MANUAL_RESTART_LOCK_HELD: "1"
            });
    }
    if (managed) {
        let stopped = module_status(STATE_UC, [ "stop-managed-sing-box-runtime", "15" ]);
        if (stopped != 0)
            return stopped;
    }
    // Restore the previous file only after the managed preparation PID exits.
    // It remains a rollback file, never a successful partial routing policy.
    if (fs.stat(backup) != null && !module_success(SINGBOX_UC, [ "restore-config-stage", backup ]))
        status = 1;
    if (managed && !had_config && fs.stat(backup) == null)
        remove_file(config_path);
    discard_singbox_config_stage(stage);
    return status;
}
function start_main() {
    let status;

    log_message("Starting Forkop", "info");

    status = validate_start_config();
    if (status != 0) {
        // Validation failures are local configuration failures. Keep the
        // durable marker until a later, verified successful start proves an
        // operator has corrected the configuration.
        permanent_start_failure = true;
        return status;
    }

    startup_config_fingerprint = external_config_fingerprint();

    status = module_status(NFT_UC, [ "ensure-bridge-netfilter-disabled" ]);
    if (status != 0)
        return start_phase_failed("bridge-netfilter", status);

    status = module_status(SUBSCRIPTION_CACHE_UC, [ "ensure-runtime-dirs" ]);
    if (status != 0)
        return start_phase_failed("runtime-dirs", status);

    status = guard_cold_lists();
    if (status != 0)
        return start_phase_failed("cold-list-guard", status);
    module_success(STATE_UC, [ "sync-time-if-needed" ]);

    if (!acquire_start_subscription_update_lock())
        return 1;

    status = prepare_subscription_caches("startup");
    if (status != 0) {
        log_message("Subscription caches are not ready. Aborted.", "fatal");
        return start_phase_failed("subscription-caches", status);
    }

    // The normal downloader must finish before a cold start references local
    // lists. A post-start download cannot recover a generator rejection.
    let has_list_sources = module_success(STATE_UC, [ "has-list-update-sources" ]);
    if (has_list_sources && !module_success(UPDATES_UC, [ "restore-list-cache" ])) {
        log_message("No valid list cache is available; downloading the configured lists before starting", "info");
        status = prepare_lists_for_cold_start();
        if (status != 0 || (!projection_pending && !module_success(UPDATES_UC, [ "runtime-list-cache-active" ]))) {
            // Missing downloaded data is retryable once the connection or
            // list source becomes available. Discard stale config failures.
            permanent_start_failure = false;
            clear_start_failure();
            log_message("Configured lists could not be downloaded; Forkop was not started. Check the list source and download connection", "fatal");
            return start_phase_failed("list-download", status == 0 ? 1 : status);
        }
    }

    status = module_status(SINGBOX_UC, [ "configure-service" ]);
    if (status != 0) {
        nft_candidate_finish(false);
        return start_phase_failed("sing-box-service-configure", status);
    }

    // Downloaded lists require a complete generation. Local-only nft
    // projections can be prepared from the local files even on a clean boot.
    let materialize_lists = projection_pending || (has_list_sources
        ? module_success(UPDATES_UC, [ "runtime-list-cache-active" ]) ||
            module_success(UPDATES_UC, [ "list-cache-valid" ])
        : module_success(STATE_UC, [ "has-nft-list-update-sources" ]));
    if (materialize_lists && !projection_pending) {
        status = command_capture(command_env({
            FORKOP_PREPARED_LIST_NFT_FILE: COLD_LIST_NFT
        }) + " " + module_command(UPDATES_UC, [ "prepare-cached-list-nft" ])).status;
        if (status != 0) {
            nft_candidate_finish(false);
            log_message("Configured list data could not be applied. Aborted.", "fatal");
            return start_phase_failed("active-list-generation", status);
        }
    }
    status = singbox_init_config(materialize_lists);
    if (status == runtime_constants.PROVIDER_DNS_UNAVAILABLE) {
        clear_start_failure();
        return status;
    }
    if (status != 0) {
        // A generator rejection is a deterministic configuration problem;
        // retrying it every time WAN comes up cannot make it valid.
        permanent_start_failure = true;
        return start_phase_failed("sing-box-config", status);
    }

    // One nft transaction includes both the validated list projection and
    // the scoped interception for any unavailable Xrust alternatives.
    let candidate_guard = RULESET_GUARD + ".candidate";
    let guarded = fs.stat(candidate_guard) != null;
    if (guarded) {
        cold_ruleset_guard = candidate_guard;
        log_message("Remote rule sets unavailable; guarding affected traffic and retrying in background", "warn");
    }
    if (!nft_candidate_begin())
        return start_phase_failed("nft-candidate-begin", 1);
    status = nft_rebuild_runtime();
    if (status == 0 && materialize_lists)
        status = module_status(UPDATES_UC, [ "apply-prepared-list-nft", COLD_LIST_NFT ]);
    remove_file(COLD_LIST_NFT);
    if (status == 0)
        status = nft_populate_runtime_sets();
    cold_ruleset_guard = "";
    if (status != 0) {
        nft_candidate_finish(false);
        return start_phase_failed("nft-runtime-sets", status);
    }
    if (!nft_candidate_finish(true)) {
        log_message("Candidate nftables policy could not be applied; the active policy was left unchanged", "fatal");
        return start_phase_failed("nft-candidate-apply", 1);
    }
    if (guarded ? !fs.rename(candidate_guard, RULESET_GUARD) :
        (fs.stat(RULESET_GUARD) != null && !fs.unlink(RULESET_GUARD)))
        return start_phase_failed("ruleset-guard-publish", 1);

    status = refresh_cron();
    if (status != 0)
        return start_phase_failed("cron-refresh", status);

    status = start_sing_box_and_wait();
    if (status != 0) {
        log_message("Xrust did not reach a stable running state after start. Aborted.", "fatal");
        return status;
    }

    status = module_status(PRIORITY_UC, [ "start-runtime" ]);
    if (status != 0) {
        log_message("Failed to start Priority runtime. Aborted.", "fatal");
        return status;
    }

    status = module_status(SUBSCRIPTION_CACHE_UC, [ "run-deferred-bootstrap", subscription_deferred_sections ]);
    if (status != 0)
        return status;

    release_start_subscription_update_lock();

    return 0;
}

function refresh_rulesets_after_start() {
    let proxy_address = setting_bool("download_lists_via_proxy", false)
        ? SB_SERVICE_MIXED_INBOUND_ADDRESS + ":" + as_string(SB_SERVICE_MIXED_INBOUND_PORT)
        : "";
    let status = module_status(RULESET_CACHE_UC, [ "refresh-if-due", proxy_address ]);

    if (status == 0) {
        log_message("Rule-set cache changed; reloading Forkop", "info");
        command_status_from_args([ SERVICE_INIT, "reload", "ruleset-cache" ]);
        return;
    }

    if (status != 1)
        log_message("Rule-set cache refresh failed", "warn");
}

function retry_guarded_rulesets() {
    let locks = require("core.locks");
    let lock = RULESET_GUARD + ".retry";
    if (!locks.acquire(lock, owner_pid()))
        return;
    if (fs.stat(RULESET_GUARD) != null && fs.stat(WATCHDOG_READY_FILE) != null &&
        fs.stat(RELOAD_STOPPED_FILE) == null && !locks.held(RELOAD_LOCK_DIR) &&
        !module_success(UI_UC, [ "package-upgrade-transition-active" ]) &&
        trim(module_output(STATE_UC, [ "xrust-watchdog-runtime-kind" ])) == "current")
        refresh_rulesets_after_start();
    locks.release(lock);
}

function start_impl() {
    let status = start_main();
    if (status != 0)
        return status;

    if (!setting_bool("dont_touch_dhcp", false)) {
        status = dnsmasq_configure(false);
        if (status != 0)
            return status;
    }
    else if (dnsmasq_has_forkop_managed_state()) {
        status = dnsmasq_restore(true);
        if (status != 0)
            return status;
    }

    if (!config_set(CONFIG_NAME + ".settings.shutdown_correctly", "0"))
        return 1;

    status = config_commit();
    if (status != 0)
        return status;

    status = module_status(STATE_UC, [
        "write-current-reload-state-clean",
        RELOAD_STATE_FILE,
        as_string(RELOAD_STATE_FORMAT),
        RULE_CONDITION_CACHE_DIR
    ]);
    if (status != 0)
        return status;

    status = module_status(DNS_FAILOVER_UC, [ "start-runtime" ]);
    if (status != 0) {
        log_message("Failed to start DNS failover runtime", "fatal");
        return status;
    }
    module_status_with_env(RULESET_CACHE_UC, [ "prune-applied" ], {
        FORKOP_SING_BOX_CONFIG_PATH: applied_xrust_config_path(xrust.CONFIG_PATH)
    });

    if (module_success(STATE_UC, [ "has-list-update-sources" ])) {
        // Serialize the two network workers. The rule-set refresh may reload
        // Xrust and must not tear down the service proxy during list I/O.
        write_file(RULESET_REFRESH_AFTER_LIST_FILE, "due\n");
        write_file(POST_START_LATENCY_FILE, "pending\n");
        module_background(UPDATES_UC, [ "list-update-after-start" ]);
    }
    else {
        module_background(LIFECYCLE_UC, [ "refresh-rulesets-after-start" ]);
    }
    module_background(DIAGNOSTICS_UC, [ "get-system-info" ]);
    return 0;
}

function stop_main(allow_process_conflict, keep_guard) {
    let status = 0;

    let process_conflict = module_success(STATE_UC, [ "sing-box-process-conflict" ]);
    // Reload must preserve the working dataplane until process ownership is
    // settled. An explicit Stop removes interception and every Xrust process.
    if (process_conflict && !allow_process_conflict) {
        log_message("Refusing Forkop stop: Xrust process ownership is ambiguous; preserving the existing runtime", "fatal");
        return 2;
    }
    if (process_conflict)
        log_message("Additional Xrust process detected; explicit Stop will terminate all Xrust runtimes", "warn");

    remove_file(WATCHDOG_READY_FILE);
    log_message("Stopping Forkop", "info");
    module_success(DNS_FAILOVER_UC, [ "stop-runtime" ]);
    module_success(PRIORITY_UC, [ "stop-runtime" ]);
    module_success(SUBSCRIPTION_CACHE_UC, [ "stop-deferred-bootstrap-worker" ]);
    module_success(UPDATES_UC, [ "stop-list-update" ]);
    remove_cron_jobs();
    // A newer list generation may intentionally live only in /tmp because
    // flash space was below the persistent-cache reserve. Keep it across an
    // in-boot service reload; a real reboot clears both /tmp and its marker.
    if (!module_success(UPDATES_UC, [ "runtime-list-cache-active" ]))
        command_success_from_args([ "find", TMP_RULESET_FOLDER, "-mindepth", "1", "-maxdepth", "1", "-type", "f", "-delete" ]);

    if (!keep_guard && command_success_from_args([ "nft", "list", "table", "inet", NFT_TABLE_NAME ]) &&
        !command_success_from_args([ "nft", "delete", "table", "inet", NFT_TABLE_NAME ]))
        status = 1;

    if (!keep_guard && !module_success(NFT_UC, [ "remove-tproxy-routing", RT_TABLE_NAME, NFT_FAKEIP_MARK ]))
        status = 1;

    let sing_box_status = module_status(STATE_UC, [
        allow_process_conflict ? "stop-all-sing-box-runtime" : "stop-managed-sing-box-runtime",
        getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15"
    ]);
    status = status || sing_box_status;
    if (!keep_guard && status == 0 && !module_success(NFT_UC, [ "restore-bridge-netfilter" ]))
        status = 1;

    return status;
}

function cleanup_failed_runtime(failed_start) {
    // The installed chain remains authoritative even if publishing its
    // bookkeeping file failed after the nft transaction.
    if (command_success_from_args([ "nft", "list", "chain", "inet", NFT_TABLE_NAME, "guard_forward" ])) {
        log_message("Keeping the installed rule-set guard after a runtime failure", "error");
        // A partially started core would satisfy the duplicate-start and
        // WAN retry checks even though DNS, workers or reload state failed.
        // Preserve a live reload's rollback state, but unwind a failed start.
        if (failed_start && stop_main(false, true) != 2)
            dnsmasq_restore_fail_safe();
        return 1;
    }
    log_message("Cleaning up Forkop runtime after failed start/reload", "info");

    let status = stop_main(false);
    if (status == 2)
        return status;
    let dns_status = dnsmasq_restore_fail_safe();
    status = status || dns_status;
    if (status == 0)
        status = mark_runtime_stopped_clean();

    if (status != 0)
        log_message("Failed to fully clean up Forkop runtime after start/reload failure", "warn");

    return status;
}

// netifd flushes every ip rule when it starts, and a device it takes down loses
// its routes. After /etc/init.d/network restart the rule at priority 105 and
// the local routes of the Forkop table are gone in both families while the core
// and the nft table keep running: what the table marks finds no route to the
// core, and nothing used to bring the routing back. A network reload, which is
// how LuCI applies network settings, flushes nothing.
function routing_lost() {
    return command_success_from_args([ "nft", "list", "table", "inet", NFT_TABLE_NAME ]) &&
        !module_success(NFT_UC, [ "transition-guard-present", NFT_TABLE_NAME ]) &&
        module_success(STATE_UC, [ "sing-box-service-running" ]) &&
        !module_success(NFT_UC, [ "tproxy-route-rule-present", RT_TABLE_NAME, NFT_FAKEIP_MARK ]);
}

// Restores the routing of a runtime that is otherwise intact. The core keeps
// running and is never restarted; the reload lock keeps this away from a
// lifecycle action, and the table check from a stop, which deletes the table
// before the routing.
// Status 0 restored the routing, 1 means a lifecycle action holds the lock,
// 2 that there was nothing to restore, 3 that the attempt failed.
function restore_routing() {
    if (!module_success(STATE_UC, [ "acquire-runtime-dir-lock", RELOAD_LOCK_DIR, owner_pid() ]))
        return 1;

    let status = 2;
    if (routing_lost()) {
        module_success(NFT_UC, [ "ensure-tproxy-route-rule", RT_TABLE_NAME, NFT_FAKEIP_MARK ]);
        if (module_success(NFT_UC, [ "tproxy-route-rule-present", RT_TABLE_NAME, NFT_FAKEIP_MARK ])) {
            log_message("The WAN came up without Forkop's routing; restored it", "info");
            status = 0;
        }
        else {
            log_message("The WAN came up without Forkop's routing and it could not be restored", "error");
            status = 3;
        }
    }

    module_success(STATE_UC, [ "release-runtime-dir-lock", RELOAD_LOCK_DIR ]);
    return status;
}

function transition_guard_present() {
    return module_success(NFT_UC, [ "transition-guard-present", NFT_TABLE_NAME ]);
}

function transition_owner_start_ticks(pid) {
    if (match(as_string(pid), /^[1-9][0-9]*$/) == null)
        return "";
    let stat = as_string(fs.readfile("/proc/" + pid + "/stat"));
    let end = rindex(stat, ") ");
    if (end < 0)
        return "";
    let fields = split(substr(stat, end + 2), " ");
    return fields[0] == "Z" ? "" : fields[19] || "";
}

function record_guarded_reload(stage_path, backup_path, cache_transaction) {
    let pid = owner_pid();
    let start_ticks = transition_owner_start_ticks(pid);
    if (start_ticks == "" || reload_core_transaction == null)
        return false;

    let dns_backup = backup_path + ".dns-failover";
    if (!reload_core_transaction.dns_snapshot_taken && fs.stat(DNS_FAILOVER_STATE_FILE) != null &&
        !common.copy_private_file_atomic(DNS_FAILOVER_STATE_FILE, dns_backup))
        return false;

    let journal = {
        version: 1, pid, start_ticks, stage_path, backup_path,
        transaction: reload_core_transaction,
        list_snapshot: list_change_rollback_dir,
        nft_batch: nft_candidate_batch_file,
        section_cache: cache_transaction,
        had_section_cache: fs.stat(SECTION_CACHE_DIR) != null
    };
    let temporary = TRANSITION_RECOVERY_FILE + "." + pid;
    if (common.write_private_json_file(temporary, journal) != null &&
        fs.rename(temporary, TRANSITION_RECOVERY_FILE))
        return true;
    remove_file(temporary);
    return false;
}

function clear_guarded_reload_recovery() {
    remove_file(TRANSITION_RECOVERY_FILE);
}

function release_reload_lock() {
    module_success(STATE_UC, [ "release-runtime-dir-lock", RELOAD_LOCK_DIR ]);
}

function finish_list_change_files(restore) {
    let path = list_change_rollback_dir;
    if (path == "")
        return true;
    remove_file(path + ".nft");
    if (restore && fs.stat(path) != null) {
        if (!common.restore_directory_snapshot(path, TMP_RULESET_FOLDER)) {
            log_message("Could not restore the previous materialized lists; retaining their rollback snapshot", "error");
            return false;
        }
    }
    else if (!command_success_from_args([ "rm", "-rf", path ]))
        return false;
    list_change_rollback_dir = "";
    return true;
}

function discard_reload_config_backup(backup_path) {
    if (as_string(backup_path) != "") {
        remove_file(backup_path);
        remove_file(backup_path + ".destination");
        if (!reload_core_transaction?.keep_dns_backup)
            remove_file(backup_path + ".dns-failover");
    }
}

function start_candidate_reload_workers(config_path, backup_path) {
    if (fs.stat(DNS_FAILOVER_STATE_FILE) != null &&
        !common.copy_private_file_atomic(DNS_FAILOVER_STATE_FILE, backup_path + ".dns-failover")) {
        log_message("Could not back up the applied DNS failover state", "error");
        return 1;
    }
    reload_core_transaction.dns_snapshot_taken = true;
    reload_core_transaction.candidate_workers_started = true;
    let status = module_status(PRIORITY_UC, [ "start-runtime" ]);
    if (status != 0) {
        log_message("Failed to start Priority runtime with the new Xrust configuration", "error");
        return status;
    }
    status = module_status(DNS_FAILOVER_UC, [ "start-runtime", "", config_path ]);
    if (status != 0)
        log_message("Failed to start DNS failover runtime with the new Xrust configuration", "error");
    return status;
}

function stop_candidate_reload_workers() {
    if (!reload_core_transaction?.candidate_workers_started)
        return;
    module_success(DNS_FAILOVER_UC, [ "stop-runtime" ]);
    module_success(PRIORITY_UC, [ "stop-runtime" ]);
    reload_core_transaction.candidate_workers_started = false;
}

function restore_reload_workers(backup_path) {
    if (!module_success(PRIORITY_UC, [ "start-runtime" ]))
        log_message("The previous Xrust runtime is active; its Priority worker could not be restarted", "warn");
    if (reload_core_transaction?.dns_snapshot_taken) {
        let dns_backup = backup_path + ".dns-failover";
        let had_state = fs.stat(dns_backup) != null;
        let restored = had_state
            ? common.copy_private_file_atomic(dns_backup, DNS_FAILOVER_STATE_FILE)
            : fs.unlink(DNS_FAILOVER_STATE_FILE) || fs.stat(DNS_FAILOVER_STATE_FILE) == null;
        if (!restored) {
            reload_core_transaction.keep_dns_backup = had_state;
            log_message(had_state
                ? "Could not restore the previous DNS failover state; backup retained at " + dns_backup
                : "Could not remove the unused DNS failover state after rollback", "error");
            return;
        }
    }
    if (!module_success(DNS_FAILOVER_UC, [ "start-runtime", "applied" ]))
        log_message("The previous Xrust runtime is active; its DNS failover worker could not be restarted", "warn");
}

function recover_interrupted_section_cache(journal) {
    let transaction = journal.section_cache;
    if (!transaction || fs.stat(transaction) == null)
        return true;
    if (index(transaction, SECTION_CACHE_DIR + ".reload.") != 0)
        return false;
    let previous = transaction + "/previous";
    if (fs.stat(previous) != null) {
        if (fs.stat(SECTION_CACHE_DIR) == null) {
            // The publisher may have stopped between the two renames.
            if (!fs.rename(previous, SECTION_CACHE_DIR))
                return false;
        }
        else {
            reload_core_transaction.section_cache = transaction;
            return finish_reload_section_cache(true);
        }
    }
    else if (!journal.had_section_cache && fs.stat(transaction + "/candidate") == null &&
        fs.stat(SECTION_CACHE_DIR) != null) {
        reload_core_transaction.section_cache = transaction;
        return finish_reload_section_cache(true);
    }
    return module_success(SINGBOX_UC, [ "finish-section-cache", transaction, "commit" ]);
}

// The caller holds the reload lock, so no newer transition can change the
// saved files or commit its own nft policy while we restore the old generation.
function recover_guarded_reload() {
    if (!transition_guard_present())
        return 0;

    let journal = read_json_file(TRANSITION_RECOVERY_FILE);
    if (journal?.version == 1 && journal.start_ticks &&
        journal.start_ticks == transition_owner_start_ticks(journal.pid))
        return 2;
    if (module_success(STATE_UC, [ "sing-box-process-conflict" ]))
        return 2;

    if (journal?.version == 1 && journal.transaction?.path && journal.transaction?.previous_path &&
        journal.backup_path && fs.stat(journal.backup_path)?.type == "file") {
        log_message("Recovering the previous Xrust configuration after an interrupted reload", "warn");
        reload_core_transaction = { ...journal.transaction, published: true,
            dns_snapshot_taken: true, candidate_workers_started: true, section_cache: "" };
        nft_candidate_batch_file = journal.nft_batch || "";
        list_change_rollback_dir = journal.list_snapshot || "";
        stop_candidate_reload_workers();
        nft_candidate_finish(false);
        let cache_restored = recover_interrupted_section_cache(journal);
        let lists_restored = finish_list_change_files(true);
        if (cache_restored && lists_restored && restore_guarded_singbox_runtime(journal.backup_path, true)) {
            restore_reload_workers(journal.backup_path);
            discard_singbox_config_stage(journal.stage_path);
            discard_reload_config_backup(journal.backup_path);
            clear_guarded_reload_recovery();
            reload_core_transaction = null;
            return 0;
        }
        log_message("Interrupted reload rollback failed; recovery files retained at " + journal.backup_path, "error");
    }
    else
        log_message("No usable rollback state for the interrupted Xrust transition", "error");

    let status = cleanup_failed_runtime();
    if (status == 0)
        clear_guarded_reload_recovery();
    return status == 0 ? 1 : status;
}

function watchdog_recover() {
    if (!module_success(STATE_UC, [ "acquire-runtime-dir-lock", RELOAD_LOCK_DIR, owner_pid() ]))
        return 2;

    let status = 2;
    if (fs.stat(WATCHDOG_READY_FILE) != null && fs.stat(RELOAD_STOPPED_FILE) == null &&
        !module_success(UI_UC, [ "package-upgrade-transition-active" ])) {
        if (transition_guard_present())
            status = recover_guarded_reload();
        else if (trim(module_output(STATE_UC, [ "xrust-watchdog-runtime-kind" ])) == "absent") {
            if (fs.stat(RULESET_GUARD) != null)
                status = start_sing_box_and_wait();
            else
                status = cleanup_failed_runtime();
        }

        // If DNS was still unavailable, allow the watchdog to verify again.
        // A successful cleanup set the stopped state and removed the marker.
        if (status != 0 && config_get(CONFIG_NAME + ".settings.shutdown_correctly", "") == "0")
            write_file(WATCHDOG_READY_FILE, "1\n");
    }
    release_reload_lock();
    return status;
}

function abort_reload(status, runtime_changed, stage_path, backup_path) {
    discard_singbox_config_stage(stage_path);
    discard_reload_config_backup(backup_path);
    finish_list_change_files(true);
    status = int(status || 0);
    if (status == 0)
        status = 1;

    if (runtime_changed)
        cleanup_failed_runtime();
    else
        remove_file(RELOAD_STATE_SNAPSHOT_FILE);

    return status;
}

function abort_guarded_transition(status, stage_path, backup_path, guard_active) {
    stop_candidate_reload_workers();
    nft_candidate_finish(false);
    discard_singbox_config_stage(stage_path);
    if (!guard_active)
        discard_reload_config_backup(backup_path);
    let cache_restored = finish_reload_section_cache(true);
    if (!finish_list_change_files(true) || !cache_restored) {
        cleanup_failed_runtime();
        return status || 1;
    }

    if (!guard_active)
        return abort_reload(status, false);

    if (fs.stat(backup_path) != null && restore_guarded_singbox_runtime(backup_path, true)) {
        restore_reload_workers(backup_path);
        discard_reload_config_backup(backup_path);
        clear_guarded_reload_recovery();
        log_message("Configuration apply failed; previous runtime restored", "warn");
        return abort_reload(status, false);
    }

    log_message("Cross-component transition rollback failed. Recovery config retained at " + backup_path, "fatal");
    cleanup_failed_runtime();
    remove_file(RELOAD_STATE_SNAPSHOT_FILE);
    return status == 0 ? 1 : status;
}

// The cold fallback below always runs behind the fail-closed guard, also when
// the hot attempt itself did not need one.
function abort_hot_to_guarded(status, stage_path, backup_path) {
    if (!transition_guard_present()) {
        if (!record_guarded_reload(stage_path, backup_path, reload_core_transaction?.section_cache || "") ||
            !module_success(NFT_UC, [ "install-transition-guard", NFT_TABLE_NAME, NFT_FAKEIP_MARK ]))
            log_message("Could not establish the guard for fallback rollback", "error");
    }
    return abort_guarded_transition(status, stage_path, backup_path, true);
}

function abort_hot_transition(status, stage_path, backup_path) {
    stop_candidate_reload_workers();
    nft_candidate_finish(false);
    if (!finish_list_change_files(true) || !finish_reload_section_cache(true))
        return abort_hot_to_guarded(status, stage_path, backup_path);
    // A queued HUP may finish late. Always request and acknowledge the old
    // config after restoring it; a momentary old hash is not sufficient.
    let restored = reload_core_transaction?.published == false ||
        (fs.stat(backup_path) != null && module_success(HOT_RELOAD_UC, [
            "restore", stage_path + ".hot-plan", backup_path
        ]));
    if (restored && module_success(STATE_UC, [ "single-ready-sing-box-runtime" ]) &&
        module_success(NFT_UC, [ "remove-transition-guard", NFT_TABLE_NAME, NFT_FAKEIP_MARK ])) {
        restore_reload_workers(backup_path);
        discard_singbox_config_stage(stage_path);
        discard_reload_config_backup(backup_path);
        clear_guarded_reload_recovery();
        log_message("Hot reload failed; previous core configuration and nft policy restored", "warn");
        return abort_reload(status, false);
    }
    return abort_hot_to_guarded(status, stage_path, backup_path);
}

function start() {
    // A current installer/updater may have recorded one exact, procd-owned
    // pre-upgrade process. Wait only for that process to exit; a legacy direct
    // opkg/apk upgrade has no marker and remains fail-closed below.
    if (fs.stat(MANAGED_UPGRADE_SING_BOX_MARKER) != null &&
        !module_success(STATE_UC, [
            "wait-managed-upgrade-sing-box-exit",
            MANAGED_UPGRADE_SING_BOX_MARKER,
            as_string(MANAGED_UPGRADE_SING_BOX_WAIT_SECONDS),
            as_string(MANAGED_UPGRADE_SING_BOX_MARKER_MAX_AGE_SECONDS)
        ])) {
        log_message("Refusing Forkop start: managed upgrade Xrust provenance did not resolve safely", "fatal");
        release_start_subscription_update_lock();
        return 1;
    }

    // A second Xrust process is not safely attributable from its executable name.
    // Do not turn this detection into a stop/restart cycle: that could remove
    // the old working nft policy while an orphan remains alive.
    if (module_success(STATE_UC, [ "sing-box-process-conflict" ])) {
        log_message("Refusing Forkop start: Xrust process ownership is ambiguous; preserving the existing runtime", "fatal");
        release_start_subscription_update_lock();
        return 1;
    }

    // Package installation can queue a second init.d start while the first
    // one is still building its runtime. initd serializes both calls with
    // reload.lock, so by the time this call acquires it the first start may
    // already have completed. Treat that coherent, sole procd-owned runtime
    // as a successful idempotent start. Without this check the second call
    // reaches start_managed_sing_box_and_verify() with a live Xrust process and
    // incorrectly classifies the first start's process as unexpected.
    //
    // Do not relax the ownership safety rule: the full stable-runtime
    // predicate requires the sole procd-owned process, ready listeners and
    // Clash API, plus Forkop's nftables/routing state. A partial or foreign
    // runtime continues through the guarded cold-start path and fails closed.
    if (module_success(STATE_UC, [
        "forkop-stably-running",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK,
        as_string(RUNTIME_STABLE_MIN_AGE)
    ])) {
        log_message("Forkop is already stably running; treating duplicate start as successful", "info");
        remove_file(RELOAD_STOPPED_FILE);
        write_file(WATCHDOG_READY_FILE, "1\n");
        release_start_subscription_update_lock();
        return 0;
    }

    remove_file(WATCHDOG_READY_FILE);
    let status = start_impl();
    release_start_subscription_update_lock();

    if (status != 0) {
        cleanup_failed_runtime(true);
        if (permanent_start_failure)
            mark_start_failure("sing_box_config");
        return status;
    }

    mark_pending_reload_if_config_changed(startup_config_fingerprint, "config_changed_during_start");

    status = module_status(STATE_UC, [
        "wait-forkop-stable-start",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK,
        as_string(RUNTIME_STABLE_MIN_AGE),
        "8"
    ]);
    if (status != 0) {
        log_message("Startup verification failed after Forkop was started; rolling back DNS changes", "warn");
        cleanup_failed_runtime(true);
        return status;
    }

    clear_runtime_config_error();
    retire_subscription_error(startup_config_fingerprint);
    // A failure marker must survive subsequent failed starts. Clearing it
    // before validation lets a detached package/boot start re-enable an
    // endless retry loop for the same invalid configuration.
    clear_start_failure();
    remove_file(RELOAD_STOPPED_FILE);
    write_file(WATCHDOG_READY_FILE, "1\n");

    // A queued reload owns the next runtime transition. initd starts it only
    // after this start action has released reload.lock; calling it here would
    // deadlock the nested init.d reload handoff.
    if (fs.stat(PENDING_RELOAD_FILE) != null) {
        log_message("Automatic latency test is deferred until the pending Forkop reload completes", "info");
        return 0;
    }

    if (fs.stat(POST_START_LATENCY_FILE) != null) {
        log_message("Automatic latency test is deferred until the post-start list and rule-set pipeline completes", "info");
        return 0;
    }

    schedule_automatic_latency_after_runtime();

    return 0;
}

function stop_impl(allow_process_conflict) {
    // Drop interception before restoring DNS so a new query cannot be sent
    // through the old proxy policy during an explicit stop.
    let stop_status = stop_main(allow_process_conflict);
    if (stop_status == 2)
        return stop_status;

    let dns_status = setting_bool("dont_touch_dhcp", false) ? dnsmasq_restore_fail_safe() : dnsmasq_restore(false);
    if (dns_status != 0) {
        dns_status = dnsmasq_restore_fail_safe();
        if (dns_status != 0)
            log_message("The previous dnsmasq configuration has not been restored", "error");
    }
    return stop_status || dns_status || mark_runtime_stopped_clean();
}

function stop() {
    // The UI and normal init.d Stop are explicit shutdowns. Package upgrades
    // and internal component transitions must retain the ownership guard.
    let internal_stop = getenv("FORKOP_INTERNAL_SERVICE_STOP") == "1" ||
        module_success(UI_UC, [ "package-upgrade-transition-active" ]) ||
        fs.stat(MANAGED_UPGRADE_SING_BOX_MARKER) != null;
    // Only an operator stop blocks the pending handoff. Failure cleanup uses
    // stop_main() directly so the queued request can recover a stopped core.
    if (!internal_stop && (!ensure_dir(RUNTIME_STATE_DIR) || !write_file(RELOAD_STOPPED_FILE, "1\n")))
        log_message("Could not record explicit stop for deferred reloads", "warn");
    return stop_impl(!internal_stop);
}

function restart_runtime_for_reload(reason) {
    if (fs.stat(RULESET_GUARD) != null && fs.stat(WATCHDOG_READY_FILE) != null) {
        log_message("Cannot restart an incomplete guarded runtime without removing interception; retrying recovery", "warn");
        return 1;
    }
    let status;
    let selector_state = capture_selector_state();

    log_message("Reload requires a full Forkop runtime restart", "info");

    status = stop_main();
    if (status != 0)
        return status;

    status = start_impl();
    if (status != 0) {
        cleanup_failed_runtime(true);
        return status;
    }

    status = module_status(STATE_UC, [
        "wait-forkop-stable-start",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK,
        as_string(RUNTIME_STABLE_MIN_AGE),
        "8"
    ]);
    if (status != 0) {
        log_message("Reload runtime restart verification failed after Forkop was started; rolling back DNS changes", "fatal");
        cleanup_failed_runtime(true);
        return status;
    }

    remove_file(RELOAD_STOPPED_FILE);
    if (reason == "list-content")
        remove_file(LIST_UPDATE_RELOAD_FILE);
    write_file(WATCHDOG_READY_FILE, "1\n");
    remove_file(RELOAD_STATE_SNAPSHOT_FILE);
    return selector_state == null ? 0 : restore_selector_state(selector_state);
}

function write_service_trigger_sync_state(changed) {
    ensure_dir(RUNTIME_STATE_DIR);
    write_file(SERVICE_TRIGGER_SYNC_FILE, as_string(changed) + "\n");
}

function parse_reload_plan(output) {
    let result = {
        changed_service_triggers: 0,
        changed_dnsmasq: 0,
        changed_sing_box: 0,
        changed_nft: 0,
        changed_cron: 0,
        changed_list: 0,
        needs_sing_box_reload: 0,
        needs_nft_rebuild: 0,
        needs_dnsmasq_configure: 0,
        needs_dnsmasq_restore: 0,
        needs_cron_refresh: 0,
        needs_list_update: 0,
        has_work: 0
    };

    for (let line in split(as_string(output), "\n")) {
        line = as_string(line);
        if (line == "")
            continue;
        let fields = split(line, "\t");
        if (length(fields) < 2)
            continue;
        let key = fields[0];
        if (result[key] != null)
            result[key] = int(fields[1] || 0);
    }

    return result;
}

function append_reload_action(actions, enabled, label) {
    if (!(enabled === true || int(enabled || 0) == 1))
        return actions;
    return actions + (actions != "" ? ", " : "") + label;
}

function reload_actions_summary(plan) {
    let actions = "";
    actions = append_reload_action(actions, plan.needs_sing_box_reload, "Xrust");
    actions = append_reload_action(actions, plan.needs_nft_rebuild, "nftables");
    actions = append_reload_action(actions, plan.needs_dnsmasq_configure || plan.needs_dnsmasq_restore, "dnsmasq");
    actions = append_reload_action(actions, plan.needs_cron_refresh, "scheduled jobs");
    actions = append_reload_action(actions, plan.needs_list_update, "remote lists");
    return actions;
}

function wait_dns_failover_state(candidate_state_path, attempts, required_successes) {
    let consecutive_successes = 0;
    for (let i = 0; i < attempts; i++) {
        let status = module_status(DNS_FAILOVER_UC, [ "verify-state", candidate_state_path, i + 1 == attempts ? "report" : "" ]);
        consecutive_successes = status == 0 ? consecutive_successes + 1 : 0;
        if (consecutive_successes == required_successes)
            return 0;
        if (i + 1 < attempts)
            command_success_from_args([ "sleep", "1" ]);
    }
    return 1;
}

// Returns 3 when the core requires a restart.
function dns_failover_hot_apply(candidate_state_path, config_path) {
    let prepared = module_capture(SINGBOX_UC, [ "prepare-dns-config", candidate_state_path ]);
    if (prepared.status != 0) return prepared.status == 3 ? 1 : prepared.status;
    let fields = split(trim(prepared.output), "\t");
    let backup = as_string(fields[1] || "");
    let stage = as_string(fields[2] || "");
    if (stage == "" || backup == "") return 1;
    let changed = fields[0] == "1";
    let status = 0;
    let published = false;
    let keep_backup = false;
    if (changed) {
        let plan = module_capture(HOT_RELOAD_UC, [ "plan", stage, config_path ]);
        if (plan.status != 0) status = 1;
        else if (trim(plan.output) != "hot") status = 3;
        else if (!module_success(DNS_FAILOVER_UC, [ "probe-candidate", candidate_state_path ])) status = 1;
        else {
            if (!common.copy_private_file_atomic(stage, config_path)) status = 1;
            else {
                published = true;
                status = module_success(HOT_RELOAD_UC, [ "apply", stage + ".hot-plan" ]) ? 0 : 1;
                if (status != 0) log_message("DNS failover hot reload was not acknowledged", "warn");
            }
        }
    }
    if (status == 0) {
        status = wait_dns_failover_state(candidate_state_path, 8, changed ? 2 : 1);
        if (status != 0) log_message("DNS failover runtime DNS verification failed", "warn");
    }
    if (status == 0 && !module_success(DNS_FAILOVER_UC, [ "commit-state", candidate_state_path ])) {
        log_message("DNS failover state publication failed", "warn");
        status = 1;
    }
    if (status != 0 && published) {
        log_message("DNS hot failover failed; restoring the acknowledged previous configuration", "warn");
        keep_backup = !module_success(HOT_RELOAD_UC, [ "restore", stage + ".hot-plan", backup ]);
        if (keep_backup)
            log_message("DNS hot failover rollback failed; recovery configuration retained at " + backup, "warn");
    }
    remove_file(stage + ".hot-plan");
    remove_file(stage);
    if (!keep_backup) remove_file(backup);
    if (status == 0 && changed) log_message("DNS failover applied with acknowledged hot reload", "info");
    return status;
}

function dns_failover_apply(candidate_state_path) {
    candidate_state_path = as_string(candidate_state_path);
    if (candidate_state_path == "" || fs.stat(candidate_state_path) == null)
        return 1;

    if (!module_success(STATE_UC, [ "acquire-runtime-dir-lock-wait", RELOAD_LOCK_DIR, owner_pid(), "2" ]))
        return 2;

    let applied = object_or_empty(read_json_file(DNS_FAILOVER_STATE_FILE));
    let config_path = as_string(applied.config_path || config_get(CONFIG_NAME + ".settings.config_path", ""));
    let hot_status = dns_failover_hot_apply(candidate_state_path, config_path);
    if (hot_status != 3) {
        release_reload_lock();
        return hot_status;
    }

    // Do not publish config.json while a vendor-provided init script can be
    // watching it. Its watcher is outside Forkop's ownership and can otherwise
    // race our controlled replacement with a second procd start.
    let transition_timeout = as_string(getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15");
    if (config_path != applied_xrust_config_path(config_path)) {
        log_message("DNS failover cannot restart the core while its configured path differs from the applied path", "warn");
        release_reload_lock();
        return 1;
    }
    if (module_status(STATE_UC, [ "stop-managed-sing-box-runtime", transition_timeout ]) != 0) {
        release_reload_lock();
        return 1;
    }

    let patch_result = module_capture(SINGBOX_UC, [ "patch-dns-config", candidate_state_path ]);
    if (patch_result.status != 0) {
        module_success(STATE_UC, [ "start-managed-sing-box-runtime", transition_timeout ]);
        release_reload_lock();
        return patch_result.status;
    }

    let fields = split(trim(patch_result.output), "\t");
    let changed = as_string(fields[0]) == "1";
    let backup_path = length(fields) > 1 ? as_string(fields[1]) : "";
    let status = module_status(STATE_UC, [ "start-managed-sing-box-runtime", transition_timeout ]);
    if (status == 0 && changed)
        status = wait_dns_failover_state(candidate_state_path, 8, 2);

    if (status == 0 && !module_success(DNS_FAILOVER_UC, [ "commit-state", candidate_state_path ]))
        status = 1;

    let keep_backup = false;
    if (status != 0 && backup_path != "") {
        log_message("DNS failover apply failed; restoring the previous Xrust configuration", "warn");
        keep_backup = !module_success(STATE_UC, [ "stop-managed-sing-box-runtime", transition_timeout ]) ||
            !module_success(SINGBOX_UC, [ "restore-dns-config", backup_path, config_path ]) ||
            !module_success(STATE_UC, [ "start-managed-sing-box-runtime", transition_timeout ]);
        if (keep_backup)
            log_message("DNS failover rollback failed; recovery configuration retained at " + backup_path, "warn");
    }

    if (backup_path != "" && !keep_backup)
        remove_file(backup_path);
    release_reload_lock();
    return status;
}

function reload_reason_for_generation(reason, pending, generation_current) {
    if (reason == "list-content" || pending)
        return generation_current ? "list-content" : "list-source-retry";
    return reason;
}

function reload(reason, cold_restart, backup_rollback) {
    reload_core_transaction = null;
    let recovery_status = recover_guarded_reload();
    if (recovery_status != 0)
        return recovery_status;
    reason = as_string(reason || "");
    let configuration_import = reason == "config-backup";
    // Retry a completed generation locally only while its source signature
    // matches UCI. Cancelling or replacing a failed edit needs a new generation
    // before the pending runtime apply can continue.
    if (reason == "list-content" || fs.stat(LIST_UPDATE_RELOAD_FILE) != null) {
        reason = reload_reason_for_generation(reason, true,
            module_success(UPDATES_UC, [ "runtime-list-cache-active" ]));
        log_message(reason == "list-content"
            ? "A committed list generation is pending runtime apply; performing a local list-content reload"
            : "Pending list generation no longer matches the settings; preparing the current list sources before applying", "info");
    }
    let status;
    // This remains false until a complete nft transaction was accepted or a
    // Xrust process reload was requested. Candidate preparation and its
    // check/apply failures have not changed the live policy.
    let runtime_changed = false;
    let force_runtime_reload = reason == "on_config_change" ? 0 : 1;
    let reload_config_fingerprint = external_config_fingerprint();
    rule_condition_cache_enabled = force_runtime_reload;

    log_message("Reloading Forkop", "info");

    status = validate_start_config();
    if (status != 0)
        return status;

    status = module_status(SUBSCRIPTION_CACHE_UC, [ "ensure-runtime-dirs" ]);
    if (status != 0)
        return status;

    // This gate must precede every reload-state capture and candidate nft
    // operation. A reload can otherwise rebuild the live dataplane before a
    // later Xrust transition notices that procd ownership is unsettled.
    // Preserve the coherent runtime until ownership has converged instead.
    if (module_success(STATE_UC, [ "sing-box-process-conflict" ])) {
        log_message("Reload refused: multiple or non-procd Xrust processes were detected; preserving the existing runtime", "fatal");
        return finish_reload_status(1, reload_config_fingerprint, reason == "pending");
    }

    if (!module_success(STATE_UC, [ "forkop-running", RT_TABLE_NAME, NFT_TABLE_NAME, NFT_FAKEIP_MARK ])) {
        log_message("Runtime state is incomplete; restarting Forkop runtime", "info");
        return finish_reload_status(restart_runtime_for_reload(reason), reload_config_fingerprint, reason == "pending");
    }

    remove_file(RELOAD_STATE_SNAPSHOT_FILE);
    status = module_status(STATE_UC, [
        "capture-reload-state",
        RELOAD_STATE_SNAPSHOT_FILE,
        as_string(RELOAD_STATE_FORMAT)
    ]);
    if (status != 0)
        return status;

    let current_reload_state_file = trim(command_output_from_args([ "mktemp" ]));
    if (current_reload_state_file == "")
        return abort_reload(1, false);

    status = module_status(STATE_UC, [
        "write-captured-reload-state",
        current_reload_state_file,
        RELOAD_STATE_SNAPSHOT_FILE,
        as_string(RELOAD_STATE_FORMAT),
        "",
        "0",
        "0"
    ]);
    if (status != 0) {
        remove_file(current_reload_state_file);
        return abort_reload(status, false);
    }

    let dnsmasq_managed_state = dnsmasq_has_forkop_managed_state() ? 1 : 0;
    let list_update_sources = module_success(STATE_UC, [ "has-list-update-sources" ]) ? 1 : 0;
    let nft_list_update_sources = module_success(STATE_UC, [ "has-nft-list-update-sources" ]) ? 1 : 0;
    let runtime_cache_needs_rebuild = 0;
    if (as_string(getenv("FORKOP_RUNTIME_CACHE_INVALIDATED") || "0") == "1" ||
        module_success(SUBSCRIPTION_CACHE_UC, [ "runtime-cache-needs-rebuild", SECTION_CACHE_DIR ]))
        runtime_cache_needs_rebuild = 1;

    let plan_result = module_capture(RELOAD_UC, [
        "plan-state-files",
        RELOAD_STATE_FILE,
        current_reload_state_file,
        as_string(force_runtime_reload),
        as_string(dnsmasq_managed_state),
        as_string(list_update_sources),
        as_string(nft_list_update_sources),
        as_string(runtime_cache_needs_rebuild)
    ]);
    remove_file(current_reload_state_file);

    if (plan_result.status != 0) {
        if (plan_result.status == 2) {
            log_message("Reload state is unavailable; restarting Forkop runtime", "info");
            return finish_reload_status(restart_runtime_for_reload(reason), reload_config_fingerprint, reason == "pending");
        }
        return abort_reload(plan_result.status, false);
    }

    let plan = parse_reload_plan(plan_result.output);
    let guarded = read_json_file(RULESET_GUARD);
    if (guarded != null && (plan.has_work || reason == "ruleset-cache" || cold_restart)) {
        plan.has_work = 1;
        plan.needs_nft_rebuild = 1;
        plan.needs_sing_box_reload = 1;
        if (guarded.projection && list_update_sources && !module_success(UPDATES_UC, [ "runtime-list-cache-active" ]))
            plan.changed_list = 1;
    }
    // A changed source must first become a complete active generation. Do not
    // publish a freshly rebuilt table without its replacement list data.
    if (reason == "list-source-retry") {
        plan.has_work = 1;
        plan.needs_nft_rebuild = 1;
        plan.needs_sing_box_reload = 1;
        plan.needs_list_update = 1;
        plan.changed_list = 1;
    }
    else if (reason == "list-content") {
        plan.has_work = 1;
        plan.needs_nft_rebuild = 1;
        plan.needs_sing_box_reload = 1;
        plan.needs_list_update = 0;
        plan.changed_list = 0;
    }
    if (cold_restart) {
        plan.has_work = 1;
        plan.needs_sing_box_reload = 1;
        plan.needs_nft_rebuild = 1;
        plan.needs_cron_refresh = 1;
    }
    if (configuration_import) {
        // A backup may change the private subscription filter bindings while
        // preserving the UCI filter names and all other core settings.
        plan.has_work = 1;
        plan.needs_sing_box_reload = 1;
    }
    if (backup_rollback) {
        // A failed import may have applied the core and nft policy before DNS
        // or cron failed. The saved reload signatures can still be the old ones.
        plan.has_work = 1;
        plan.changed_service_triggers = 1;
        plan.needs_sing_box_reload = 1;
        plan.needs_nft_rebuild = 1;
        plan.needs_cron_refresh = 1;
        let dont_touch_dhcp = setting_bool("dont_touch_dhcp", false);
        plan.needs_dnsmasq_configure = !dont_touch_dhcp ? 1 : 0;
        plan.needs_dnsmasq_restore = dont_touch_dhcp && dnsmasq_managed_state ? 1 : 0;
        // The backup journal restored the preceding generation independently
        // of the current reload-state signatures. Rebuild the old policy from
        // that local generation even when the rejected import changed sources.
        let cached_lists = list_update_sources && (
            module_success(UPDATES_UC, [ "runtime-list-cache-active" ]) ||
            module_success(UPDATES_UC, [ "list-cache-valid" ]));
        plan.changed_list = list_update_sources && !cached_lists ? 1 : 0;
        plan.needs_list_update = plan.changed_list;
        if (cached_lists)
            reason = "list-content";
    }
    write_service_trigger_sync_state(plan.changed_service_triggers);

    if (plan.has_work == 0) {
        status = module_status(STATE_UC, [
            "write-captured-reload-state",
            RELOAD_STATE_FILE,
            RELOAD_STATE_SNAPSHOT_FILE,
            as_string(RELOAD_STATE_FORMAT),
            RULE_CONDITION_CACHE_DIR,
            "1",
            "1"
        ]);
        if (status == 0)
            log_message("Reload skipped: runtime-relevant configuration is unchanged", "info");
        return finish_reload_status(status, reload_config_fingerprint, reason == "pending");
    }

    let actions = reload_actions_summary(plan);
    if (actions != "")
        log_message("Applying reload changes: " + actions, "info");

    // Prepare the materialized list generation while the old runtime serves.
    // Lists owned entirely by the Xrust cache are handled by config staging.
    let prepared_list_nft = "";
    if (plan.changed_list == 1) {
        list_change_rollback_dir = RELOAD_STATE_SNAPSHOT_FILE + ".lists";
        // Even with the same nft declarations, preparation can repair a
        // missing subnet source with different bytes. Replay such sources.
        if (nft_list_update_sources == 1)
            plan.needs_nft_rebuild = 1;
        if (plan.needs_nft_rebuild == 1) {
            prepared_list_nft = list_change_rollback_dir + ".nft";
            remove_file(prepared_list_nft);
        }
        status = module_status_with_env(UPDATES_UC, [ "prepare-list-change" ], {
            FORKOP_LIST_UPDATE_PREPARE_ONLY: "1",
            FORKOP_MANUAL_RESTART_LOCK_HELD: "1",
            FORKOP_LIST_CHANGE_ROLLBACK_DIR: list_change_rollback_dir,
            FORKOP_PREPARED_LIST_NFT_FILE: prepared_list_nft
        });
        if (status != 0)
            return abort_reload(status, false);
        if (!write_file(LIST_UPDATE_RELOAD_FILE, "apply-pending\n"))
            return abort_reload(1, false);
        reason = "list-content";
        plan.changed_list = 0;
        plan.needs_list_update = 0;
        plan.needs_sing_box_reload = 1;
    }
    else if (reason == "list-content" || (plan.needs_nft_rebuild == 1 && nft_list_update_sources == 1)) {
        // Snapshot the applied files first. Both Xrust and nft must consume
        // the same materialized lists, including on an offline retry.
        list_change_rollback_dir = RELOAD_STATE_SNAPSHOT_FILE + ".lists";
        prepared_list_nft = list_change_rollback_dir + ".nft";
        status = module_status_with_env(UPDATES_UC, [ "snapshot-list-files" ], {
            FORKOP_LIST_CHANGE_ROLLBACK_DIR: list_change_rollback_dir
        });
        if (status != 0)
            return abort_reload(status, false);
        let prepared = command_capture(command_env({
            FORKOP_PREPARED_LIST_NFT_FILE: prepared_list_nft
        }) + " " + module_command(UPDATES_UC, [ "prepare-cached-list-nft" ]));
        if (prepared.status != 0)
            return abort_reload(prepared.status, false);
        if (trim(prepared.output) == "changed")
            plan.needs_sing_box_reload = 1;
    }
    let list_materialization_prepared = list_change_rollback_dir != "";

    // A staged config and a checked nft batch must both exist before the
    // first live transition. The old Xrust process keeps its in-memory
    // config while this preparation runs.
    let staged_singbox_config = "";
    let staged_singbox_backup = "";
    let transition_guard_active = false;
    let hot_reload = false;
    let needs_singbox_transition = plan.needs_sing_box_reload == 1;
    let sing_box_config_path = "";
    if (needs_singbox_transition) {
        sing_box_config_path = config_get(CONFIG_NAME + ".settings.config_path", "");
        let previous_path = applied_xrust_config_path(xrust.CONFIG_PATH);
        if (sing_box_config_path == "" || previous_path == "")
            return abort_reload(1, false);
        reload_core_transaction = { path: sing_box_config_path, previous_path, published: false };
        let moving_config = previous_path != sing_box_config_path;
        staged_singbox_config = trim(command_output_from_args([ "mktemp" ]));
        staged_singbox_backup = trim(command_output_from_args([ "mktemp" ]));
        if (staged_singbox_config == "" || staged_singbox_backup == "")
            return abort_reload(1, false, staged_singbox_config, staged_singbox_backup);
        status = singbox_prepare_config_stage(staged_singbox_config, list_materialization_prepared);
        if (status != 0)
            return abort_reload(status, false, staged_singbox_config, staged_singbox_backup);
        if (!moving_config) {
            let hot_plan = module_capture(HOT_RELOAD_UC, [ "plan", staged_singbox_config, previous_path ]);
            if (hot_plan.status != 0) {
                log_message("Hot reload candidate rejected before changing the running core", "error");
                return abort_reload(hot_plan.status, false, staged_singbox_config, staged_singbox_backup);
            }
            hot_reload = !cold_restart && trim(hot_plan.output) == "hot";
        }
        // Back up the applied file, even when the candidate's destination
        // has never been used. Preserve an existing inactive destination too.
        if (!common.copy_private_file_atomic(previous_path, staged_singbox_backup) ||
            (moving_config && fs.stat(sing_box_config_path) != null &&
                !common.copy_private_file_atomic(sing_box_config_path, staged_singbox_backup + ".destination")))
            return abort_reload(1, false, staged_singbox_config, staged_singbox_backup);
        if (hot_reload && !module_success(SINGBOX_UC, [ "configure-service", previous_path ]))
            return abort_reload(1, false, staged_singbox_config, staged_singbox_backup);
    }

    if (plan.needs_nft_rebuild == 1) {
        log_message("Rebuilding nftables rules", "info");
        if (!nft_candidate_begin())
            return abort_reload(1, false, staged_singbox_config, staged_singbox_backup);
        status = nft_rebuild_runtime();
        if (status != 0) {
            nft_candidate_finish(false);
            return abort_reload(status, runtime_changed, staged_singbox_config, staged_singbox_backup);
        }
        // These commands were prepared before creating the core config.
        // A missing fragment must not cause another read of the sources.
        if (prepared_list_nft != "" && !module_success(UPDATES_UC, [ "apply-prepared-list-nft", prepared_list_nft ])) {
            nft_candidate_finish(false);
            log_message("Prepared list rules could not be appended to the nftables candidate", "fatal");
            return abort_reload(1, runtime_changed, staged_singbox_config, staged_singbox_backup);
        }
        // Inline/source-aware sets are part of the same candidate, not a
        // post-commit append. List-derived elements above use the active
        // generation and are recorded in this very batch as well.
        status = nft_populate_runtime_sets();
        if (status != 0) {
            nft_candidate_finish(false);
            return abort_reload(status, runtime_changed, staged_singbox_config, staged_singbox_backup);
        }
        if (!needs_singbox_transition && list_materialization_prepared &&
            external_config_fingerprint() != reload_config_fingerprint) {
            mark_pending_reload("config_changed_during_reload");
            nft_candidate_finish(false);
            return abort_reload(1, false);
        }
        // When Xrust also changes, retain this checked candidate until the
        // new process is ready behind the temporary fail-closed guard.
        if (needs_singbox_transition && !nft_candidate_validate()) {
            nft_candidate_finish(false);
            log_message("Candidate nftables policy failed validation; active policy was left unchanged", "fatal");
            return abort_reload(1, runtime_changed, staged_singbox_config, staged_singbox_backup);
        }
        if (!needs_singbox_transition && !nft_candidate_finish(true, false)) {
            if (status == 0)
                log_message("Candidate nftables policy failed validation or apply; active policy was left unchanged", "fatal");
            return abort_reload(status == 0 ? 1 : status, runtime_changed);
        }
        if (!needs_singbox_transition) {
            runtime_changed = true;
            finish_list_change_files(false);
        }
    }

    if (needs_singbox_transition) {
        if (list_materialization_prepared && external_config_fingerprint() != reload_config_fingerprint) {
            mark_pending_reload("config_changed_during_reload");
            nft_candidate_finish(false);
            return abort_reload(1, false, staged_singbox_config, staged_singbox_backup);
        }
        let cache_transaction = SECTION_CACHE_DIR + ".reload." + owner_pid();
        // The guard is installed atomically in the existing table after
        // mangle marking and before TPROXY. It is the only unavoidable
        // cross-component window: protected packets are dropped, never sent
        // to a process with a different routing generation. A hot reload
        // with an unchanged nft policy has no such window: the same process
        // swaps its routing at once, so traffic keeps flowing.
        if (!hot_reload || nft_candidate_batch_file != "") {
            if (!record_guarded_reload(staged_singbox_config, staged_singbox_backup, cache_transaction))
                return abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, false);
            if (!module_success(NFT_UC, [ "install-transition-guard", NFT_TABLE_NAME, NFT_FAKEIP_MARK ])) {
                clear_guarded_reload_recovery();
                return abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, false);
            }
            transition_guard_active = true;
        }
        // Candidate failures above leave the old core and its workers in place.
        module_success(DNS_FAILOVER_UC, [ "stop-runtime" ]);
        module_success(PRIORITY_UC, [ "stop-runtime" ]);
        if (hot_reload) {
            log_message("Applying Xrust configuration with acknowledged hot reload", "info");
            if (!module_success(SINGBOX_UC, [ "publish-reload-config", staged_singbox_config, sing_box_config_path ]))
                return abort_hot_transition(1, staged_singbox_config, staged_singbox_backup);
            reload_core_transaction.published = true;
            status = module_status(HOT_RELOAD_UC, [ "apply", staged_singbox_config + ".hot-plan" ]);
            if (status != 0 || getenv("FORKOP_HOT_RELOAD_FAIL_PHASE") == "after-apply")
                return abort_hot_transition(status || 1, staged_singbox_config, staged_singbox_backup);
            clear_runtime_config_error();
        }
        else {
            if (module_status(STATE_UC, [
                "stop-managed-sing-box-runtime",
                as_string(getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15")
            ]) != 0)
                return abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
            // Do not run the eager full-config check while the old runtime is
            // still resident. On 256 MiB routers their combined peak can trigger
            // the OOM killer even though either process runs safely on its own.
            if (!module_success(SINGBOX_UC, [ "validate-config-stage", staged_singbox_config ])) {
                set_runtime_config_error("The generated Xrust configuration is invalid. Previous configuration recovery was requested. Correct the settings and apply them again; see the system log for details.");
                return abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
            }
            clear_runtime_config_error();
            if (!module_success(SINGBOX_UC, [ "publish-reload-config", staged_singbox_config, sing_box_config_path ]))
                return abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
            reload_core_transaction.published = true;
            if (!module_success(SINGBOX_UC, [ "configure-service", sing_box_config_path ]))
                return abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
            status = module_status(STATE_UC, [
                "start-managed-sing-box-runtime",
                as_string(getenv("FORKOP_SING_BOX_RELOAD_PID_TIMEOUT") || "15")
            ]);
            if (status != 0)
                return abort_guarded_transition(status, staged_singbox_config, staged_singbox_backup, transition_guard_active);
        }
        status = module_status(STATE_UC, [
            "wait-forkop-stable-start",
            RT_TABLE_NAME,
            NFT_TABLE_NAME,
            NFT_FAKEIP_MARK,
            as_string(SING_BOX_START_STABLE_MIN_AGE),
            as_string(SING_BOX_START_VERIFY_TIMEOUT)
        ]);
        if (status != 0) {
            log_message("Reload verification failed after Xrust was reloaded; restoring the previous coherent runtime", "fatal");
            return hot_reload ? abort_hot_transition(status, staged_singbox_config, staged_singbox_backup) : abort_guarded_transition(status, staged_singbox_config, staged_singbox_backup, transition_guard_active);
        }
        if (!module_success(SINGBOX_UC, [ "publish-section-cache", staged_singbox_config, cache_transaction ]))
            return hot_reload ? abort_hot_transition(1, staged_singbox_config, staged_singbox_backup) : abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
        reload_core_transaction.section_cache = cache_transaction;

        // Both workers consume the candidate's published section cache. Start
        // them while the previous policy and all recovery files remain intact.
        status = start_candidate_reload_workers(sing_box_config_path, staged_singbox_backup);
        if (status != 0)
            return hot_reload ? abort_hot_transition(status, staged_singbox_config, staged_singbox_backup) : abort_guarded_transition(status, staged_singbox_config, staged_singbox_backup, transition_guard_active);

        let replacing_nft = nft_candidate_batch_file != "";
        if (replacing_nft && !nft_candidate_finish(true, true))
            return hot_reload ? abort_hot_transition(1, staged_singbox_config, staged_singbox_backup) : abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
        if (transition_guard_active && !replacing_nft && !module_success(NFT_UC, [ "remove-transition-guard", NFT_TABLE_NAME, NFT_FAKEIP_MARK ]))
            return hot_reload ? abort_hot_transition(1, staged_singbox_config, staged_singbox_backup) : abort_guarded_transition(1, staged_singbox_config, staged_singbox_backup, transition_guard_active);
        clear_guarded_reload_recovery();
        transition_guard_active = false;
        if (hot_reload) {
            let closed = module_capture(HOT_RELOAD_UC, [ "close-retired", staged_singbox_backup, sing_box_config_path ]);
            if (closed.status != 0)
                log_message("Configuration applied, but closing connections of removed rule sets failed", "warn");
            else if (int(trim(closed.output)) > 0)
                log_message("Closed " + trim(closed.output) + " connections of removed rule sets", "info");
        }
        finish_reload_section_cache(false);
        if (!module_success(SINGBOX_UC, [ "commit-ruleset-stage", staged_singbox_config ]))
            log_message("Configuration applied, but the remote rule-set schedule could not be saved", "warn");
        if (guarded != null)
            remove_file(RULESET_GUARD);
        discard_singbox_config_stage(staged_singbox_config);
        discard_reload_config_backup(staged_singbox_backup);
        finish_list_change_files(false);
    }

    let dns_status = 0;
    if (plan.needs_dnsmasq_configure == 1 || plan.needs_dnsmasq_restore == 1) {
        let action = plan.needs_dnsmasq_configure == 1 ? "configure" : "restore";
        dns_status = dns_apply_status([ action, "force", "reload" ]);
        if (dns_status == 0) {
            dns_status = module_status(STATE_UC, [ "refresh-reload-dnsmasq-signature", RELOAD_STATE_SNAPSHOT_FILE ]);
            if (dns_status != 0)
                log_message("Could not record the applied dnsmasq settings; queued a retry", "warn");
        }
        else
            log_message("dnsmasq apply failed; retaining the verified Forkop runtime", "warn");
        if (dns_status != 0)
            mark_pending_reload("dnsmasq_reload_failed");
    }

    if (plan.needs_cron_refresh == 1) {
        status = refresh_cron();
        if (status != 0)
            return abort_reload(status, false);
    }

    status = finish_reload_status(module_status(STATE_UC, [
        "write-captured-reload-state",
        RELOAD_STATE_FILE,
        RELOAD_STATE_SNAPSHOT_FILE,
        as_string(RELOAD_STATE_FORMAT),
        RULE_CONDITION_CACHE_DIR,
        "1",
        "1",
        dns_status != 0 ? "dnsmasq-pending" : ""
    ]), reload_config_fingerprint, reason == "pending");
    if (status != 0)
        return status;

    // Clear the durable retry request only after the complete local apply
    // committed its reload state. A failed candidate/guarded transition
    // returns above and deliberately leaves the marker intact.
    if (reason == "list-content")
        remove_file(LIST_UPDATE_RELOAD_FILE);

    if (needs_singbox_transition)
        module_success(RULESET_CACHE_UC, [ "prune-applied" ]);

    finish_list_change_files(false);
    // Required remote rule sets were materialized with the staged config.
    // Existing valid bytes stay offline; periodic workers own freshness.
    return dns_status;
}

function reload_tracked(reason) {
    if (as_string(getenv("FORKOP_UI_ACTION_TRACKED") || "0") == "1")
        return reload(reason);

    let job_id = trim(module_output(UI_UC, [ "service-action-begin-if-idle", "reload", "runtime_reload" ]));
    if (job_id != "")
        module_success(UI_UC, [ "service-action-update-pid", job_id, owner_pid() ]);

    let status = reload(reason);
    if (job_id != "")
        module_success(UI_UC, [ "service-action-finish-after-command", "reload", job_id, as_string(status) ]);

    return status;
}

function holds_backup_lock(path, owner) {
    return match(owner, /^[1-9][0-9]*$/) != null &&
        trim(fs.readfile(path + "/pid")) == owner &&
        command_success_from_args([ "kill", "-0", owner ]);
}

function backup_recover_reload(owner) {
    if (!holds_backup_lock(RELOAD_LOCK_DIR, as_string(owner)))
        return 2;

    let status = recover_guarded_reload();
    // The guarded recovery may have stopped an incomplete runtime. Once its
    // guard is gone, backup recovery can restore the files and start it again.
    return status == 1 && !transition_guard_present() ? 0 : status;
}

function backup_apply(owner, operation, expected_path) {
    owner = as_string(owner);
    if ((operation != "apply" && operation != "rollback") || !expected_path ||
        !holds_backup_lock(RELOAD_LOCK_DIR, owner) || !holds_backup_lock(SUBSCRIPTION_UPDATE_LOCK_DIR, owner))
        return 2;

    let fingerprint = external_config_fingerprint(expected_path);
    let delta = (getenv("FORKOP_UCI_SAVE_DIR") || "/tmp/.uci") + "/" + CONFIG_NAME;
    let configuration_matches = () => fingerprint != "" && fingerprint == external_config_fingerprint() &&
        (fs.stat(delta)?.size || 0) == 0;
    if (!configuration_matches())
        return 1;
    backup_lock_owner = owner;
    let status = reload("config-backup", false, operation == "rollback");
    if (status != 0)
        return status;

    if (subscription_deferred_sections != "" ||
        !module_success(STATE_UC, [ "forkop-stably-running", RT_TABLE_NAME, NFT_TABLE_NAME,
            NFT_FAKEIP_MARK, as_string(RUNTIME_STABLE_MIN_AGE) ]) ||
        !configuration_matches())
        return 1;
    // A verified rollback rebuilt the old nft and core policy even if a
    // restored retry marker belonged to a preceding, obsolete generation.
    if (fs.lstat(LIST_UPDATE_RELOAD_FILE) &&
        (operation != "rollback" || !fs.unlink(LIST_UPDATE_RELOAD_FILE)))
        return 1;

    // WAN and configuration-change trigger registration is normally done
    // by init.d after it releases the reload lock. Use the same trigger plan
    // directly here to avoid re-entering the init.d/procd lock while importing.
    status = module_status(LIB_DIR + "/service/initd.uc", [ "sync-backup-service-triggers" ]);
    return status == 0 && !configuration_matches() ? 1 : status;
}

function reload_reason_fixture(reason) {
    reason = as_string(reason || "");
    reason = reload_reason_for_generation(reason, fs.stat(LIST_UPDATE_RELOAD_FILE) != null,
        as_string(ARGV[2] || "1") == "1");
    print(reason, "\n");
}

function restart() {
    if (module_success(UI_UC, [ "package-upgrade-transition-active" ])) {
        log_message("Refusing Forkop restart: package upgrade owns the service transition", "warn");
        return 1;
    }
    log_message("Restarting Forkop", "info");

    // Do not let any restart caller bypass the same ownership check as cold
    // start. In particular, delayed startup recovery must never stop an
    // unknown runtime merely to make room for Forkop.
    if (module_success(STATE_UC, [ "sing-box-process-conflict" ])) {
        log_message("Refusing Forkop restart: Xrust process ownership is ambiguous; preserving the existing runtime", "fatal");
        return 1;
    }

    // Reuse the staged cold transition for a working runtime. Interception
    // and DNS survive while the core is replaced behind the transition guard.
    if (module_success(STATE_UC, [ "forkop-running", RT_TABLE_NAME, NFT_TABLE_NAME, NFT_FAKEIP_MARK ])) {
        let selector_state = capture_selector_state();
        if (selector_state == null)
            log_message("Could not read the current server selection before restarting the runtime", "warn");
        let status = reload("restart", true);
        if (status == 0)
            remove_file(RELOAD_STOPPED_FILE);
        let restore_status = selector_state == null ? 0 : restore_selector_state(selector_state);
        return status || restore_status;
    }

    let selector_state = capture_selector_state();
    // Restart is one runtime transition, not an explicit DNS shutdown. Keep
    // the existing dnsmasq transaction and local forwarding while the core
    // is unavailable: a retry is preferable to caching real addresses that
    // bypass FakeIP interception after startup. Failed transitions still
    // restore the original resolver through cleanup_failed_runtime().
    let status = stop_main(false);
    if (status != 0) {
        if (status != 2)
            cleanup_failed_runtime();
        return status;
    }

    status = start_impl();
    if (status != 0) {
        cleanup_failed_runtime(true);
        return status;
    }

    if (module_success(STATE_UC, [
        "forkop-stably-running",
        RT_TABLE_NAME,
        NFT_TABLE_NAME,
        NFT_FAKEIP_MARK,
        as_string(RUNTIME_STABLE_MIN_AGE)
    ])) {
        remove_file(RELOAD_STOPPED_FILE);
        write_file(WATCHDOG_READY_FILE, "1\n");
        return selector_state == null ? 0 : restore_selector_state(selector_state);
    }

    log_message("Restart verification failed after Forkop was started; stopping Forkop runtime", "fatal");
    cleanup_failed_runtime(true);
    return 1;
}

// This path is intentionally not used by init.d restart, UCI reload, cron, or
// background workers. LuCI's explicit restart first prepares each cache using
// the existing transactional update implementations, then makes one full
// stop/start transition. None of the prepare modes reload the live runtime.
function manual_restart() {
    log_message("Preparing fresh remote data for manual Forkop restart", "info");

    // Keep lifecycle reloads out of the interval between atomic cache
    // publication and the final stop/start. The prepare workers inherit this
    // ownership and therefore do not release or reacquire the same lock.
    if (!module_success(STATE_UC, [ "acquire-runtime-dir-lock", RELOAD_LOCK_DIR, owner_pid() ])) {
        log_message("Manual restart deferred because another runtime transition is active", "warn");
        return 75;
    }
    if (fs.lstat(BACKUP_PENDING_DIR)) {
        release_reload_lock();
        log_message("Manual restart deferred until the configuration backup is recovered", "warn");
        return 75;
    }

    // A new runtime may schedule its own latency test. Invalidate the previous
    // generation first so its worker exits at the next batch boundary instead
    // of resuming alongside the new runtime.
    if (fs.stat(AUTOMATIC_LATENCY_PENDING_FILE) != null) {
        remove_file(AUTOMATIC_LATENCY_PENDING_FILE);
        log_message("Canceled the previous automatic latency test before manual Forkop restart", "info");
    }

    let prepare_env = { FORKOP_MANUAL_RESTART_LOCK_HELD: "1" };

    if (module_status_with_env(UPDATES_UC, [ "subscription-prepare-only", "", "" ], prepare_env) != 0) {
        module_success(STATE_UC, [ "release-runtime-dir-lock", RELOAD_LOCK_DIR ]);
        log_message("Manual restart aborted: subscriptions could not be prepared; the running runtime was preserved", "error");
        return 1;
    }
    if (module_success(STATE_UC, [ "has-list-update-sources" ])) {
        if (module_status_with_env(UPDATES_UC, [ "list-update" ], {
            FORKOP_LIST_UPDATE_PREPARE_ONLY: "1",
            FORKOP_MANUAL_RESTART_LOCK_HELD: "1"
        }) != 0) {
            // Use the same validated generation as an ordinary start. A
            // cache for different list settings cannot satisfy this check.
            if (!module_success(UPDATES_UC, [ "restore-list-cache" ])) {
                module_success(STATE_UC, [ "release-runtime-dir-lock", RELOAD_LOCK_DIR ]);
                log_message("Manual restart aborted: lists could not be refreshed and no usable list cache is available", "error");
                return 1;
            }
            log_message("Lists could not be refreshed; using the validated list cache for manual restart", "warn");
        }
    }

    // lifecycle.uc deliberately does not import updates.uc helpers. Keep the
    // ruleset refresh on the same lists proxy policy as its scheduled path.
    let ruleset_proxy_address = setting_bool("download_lists_via_proxy", false)
        ? SB_SERVICE_MIXED_INBOUND_ADDRESS + ":" + as_string(SB_SERVICE_MIXED_INBOUND_PORT)
        : "";
    let ruleset_status = module_status(RULESET_CACHE_UC, [ "refresh-for-restart", ruleset_proxy_address ]);
    if (ruleset_status > 1) {
        module_success(STATE_UC, [ "release-runtime-dir-lock", RELOAD_LOCK_DIR ]);
        log_message("Manual restart aborted: remote rule sets could not be prepared; the running runtime was preserved", "error");
        return 1;
    }

    log_message("Performing manual Forkop restart", "info");
    let status = restart();
    if (status == 0 && command_success_from_args([ "test", "-x", STEERING_HELPER ]))
        command_success_from_args([ STEERING_HELPER, "apply" ]);
    module_success(STATE_UC, [ "release-runtime-dir-lock", RELOAD_LOCK_DIR ]);
    return status;
}

function package_manager_remove_if_installed(package_name) {
    package_name = as_string(package_name);
    if (command_success_from_args([ "sh", "-c", "command -v apk" ])) {
        if (command_success_from_args([ "apk", "info", "-e", package_name ]))
            command_success_from_args([ "apk", "del", package_name ]);
        return;
    }

    if (module_success(PACKAGES_UC, [ "opkg-installed", package_name ]))
        command_success_from_args([ "opkg", "remove", "--force-depends", package_name ]);
}

function uninstall() {
    log_message("Uninstalling Forkop", "info");

    let service_installed = fs.stat(SERVICE_INIT) != null;
    if (service_installed) {
        let status = stop_impl(false);
        if (status != 0)
            return status;
    }

    let canonical_service = "/etc/init.d/forkop";
    let canonical_installed = fs.stat(canonical_service) != null;
    if (canonical_installed &&
        !command_success_from_args([ "env", "FORKOP_INTERNAL_SERVICE_STOP=1", canonical_service, "stop" ]))
        return 1;

    if (service_installed)
        command_success_from_args([ SERVICE_INIT, "disable" ]);
    if (canonical_installed && SERVICE_INIT != canonical_service)
        command_success_from_args([ canonical_service, "disable" ]);
    dnsmasq_restore_fail_safe();

    package_manager_remove_if_installed(constants.FORKOP_I18N_PACKAGE);
    package_manager_remove_if_installed(constants.FORKOP_LUCI_PACKAGE);

    command_success_from_args([ "rm", "-rf", "/usr/lib/forkop" ]);
    // The precompiled copy of the library the sources above fed.  It can no
    // longer be resolved once they are gone, but leaving it occupies tmpfs
    // until the next boot.
    command_success_from_args([ "rm", "-rf",
        getenv("FORKOP_BYTECODE_CACHE_DIR") || "/var/run/forkop/bytecode" ]);
    command_success_from_args([ "rm", "-rf", LUCI_VIEW_DIR ]);
    remove_file(SERVICE_INIT);
    remove_file(BIN_PATH);
    remove_file("/usr/share/luci/menu.d/luci-app-forkop.json");
    remove_file("/usr/share/rpcd/acl.d/luci-app-forkop.json");
    remove_file("/etc/uci-defaults/50_luci-forkop");
    command_success_from_args([ "find", "/usr/lib/lua/luci/i18n", "-maxdepth", "1", "-type", "f", "-name", LUCI_I18N_DOMAIN + ".*.lmo", "-delete" ]);
    remove_file("/usr/lib/lua/luci/i18n/" + LUCI_I18N_DOMAIN + ".ru.lua");
    remove_file("/usr/lib/lua/luci/i18n/" + LUCI_I18N_DOMAIN + ".en.lua");
    command_success("rm -f /var/luci-indexcache* /tmp/luci-indexcache* 2>/dev/null");
    if (fs.stat("/etc/init.d/rpcd") != null)
        command_success_from_args([ "/etc/init.d/rpcd", "reload" ]);

    print("{\"removed\":true}\n");
    return 0;
}

function enable_service() {
    return command_status_from_args([ SERVICE_INIT, "enable" ]);
}

function post_start_latency() {
    if (fs.stat(POST_START_LATENCY_FILE) == null)
        return 0;
    if (fs.stat(PENDING_RELOAD_FILE) != null) {
        log_message("Automatic latency test remains deferred while the post-start pipeline hands off a pending reload", "info");
        return 0;
    }
    remove_file(POST_START_LATENCY_FILE);
    schedule_automatic_latency_after_runtime();
    return 0;
}

function disable_service() {
    return command_status_from_args([ SERVICE_INIT, "disable" ]);
}

let mode = ARGV[0] || "";
let status = 1;

if (mode == "main")
    status = start_main();
else if (mode == "start")
    status = start();
else if (mode == "stop")
    status = stop();
else if (mode == "reload")
    status = reload_tracked(ARGV[1] || "");
else if (mode == "backup-apply")
    status = backup_apply(ARGV[1], ARGV[2], ARGV[3]);
else if (mode == "backup-recover-reload")
    status = backup_recover_reload(ARGV[1]);
else if (mode == "reload-reason-fixture") {
    reload_reason_fixture(ARGV[1] || "");
    status = 0;
}
else if (mode == "restore-routing")
    status = restore_routing();
else if (mode == "watchdog-recover")
    status = watchdog_recover();
else if (mode == "retry-guarded-rulesets") {
    retry_guarded_rulesets();
    status = 0;
}
else if (mode == "dns-failover-apply")
    status = dns_failover_apply(ARGV[1] || "");
else if (mode == "restart")
    status = restart();
else if (mode == "manual-restart")
    status = manual_restart();
else if (mode == "refresh-rulesets-after-start") {
    refresh_rulesets_after_start();
    status = 0;
}
else if (mode == "post-start-latency")
    status = post_start_latency();
else if (mode == "enable")
    status = enable_service();
else if (mode == "disable")
    status = disable_service();
else if (mode == "save-selector-state")
    status = save_selector_state(ARGV[1], ARGV[2]);
else if (mode == "restore-selector-state")
    status = restore_saved_selector_state(ARGV[1]);
else if (mode == "dnsmasq-restore" || mode == "restore-dnsmasq")
    status = dnsmasq_restore_fail_safe();
else if (mode == "uninstall")
    status = uninstall();
else {
    warn("Usage: service/lifecycle.uc <start|stop|reload|restart|manual-restart|main|enable|disable|dnsmasq-restore|uninstall> ...\n");
    status = 1;
}

release_start_subscription_update_lock();
exit(status);
