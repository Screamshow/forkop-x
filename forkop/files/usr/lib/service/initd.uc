#!/usr/bin/env ucode

let fs = require("fs");
let locks = require("core.locks");
let process_identity = require("core.process_identity");
let bytecode = require("core.bytecode");
let constants = require("core.constants");
let uci_core = require("core.uci");
let clash_api = require("xrust.clash_api");

function as_string(value) {
    return value == null ? "" : "" + value;
}

function constant_value(name, fallback) {
    let value = constants[name];
    return value == null ? as_string(fallback) : as_string(value);
}

const CONFIG_NAME = getenv("FORKOP_CONFIG_NAME") || constant_value("FORKOP_CONFIG_NAME", "forkop");
// Resolved once for the whole procd path: every module and command started
// below receives it, so the reload a config change triggers loads precompiled
// modules instead of parsing them again in each of its processes.
const LIB_DIR = getenv("FORKOP_LIB") || bytecode.refresh();
const BIN_PATH = getenv("FORKOP_BIN") || constant_value("FORKOP_BIN", "/usr/bin/forkop");
const SERVICE_INIT = getenv("FORKOP_SERVICE_INIT") || constant_value("FORKOP_SERVICE_INIT", "/etc/init.d/forkop");
const SERVICE_NAME = getenv("FORKOP_SERVICE_NAME") || constant_value("FORKOP_SERVICE_NAME", "forkop");
const CONFIG_FILE = getenv("FORKOP_CONFIG_FILE") || "/etc/config/" + CONFIG_NAME;
const RELOAD_LOCK_DIR = getenv("FORKOP_RELOAD_LOCK_DIR") || "/var/run/forkop.reload.lock";
const RUNTIME_STATE_DIR = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const PENDING_RELOAD_FILE = getenv("FORKOP_PENDING_RELOAD_FILE") || RUNTIME_STATE_DIR + "/reload.pending";
const CLAIMED_RELOAD_FILE = PENDING_RELOAD_FILE + ".applying";
const RELOAD_STOPPED_FILE = PENDING_RELOAD_FILE + ".stopped";
const PENDING_RELOAD_MAX_RETRIES = 3;
const START_RETRY_FILE = getenv("FORKOP_START_RETRY_FILE") || RUNTIME_STATE_DIR + "/start.retry";
const START_RETRY_PID_FILE = getenv("FORKOP_START_RETRY_PID_FILE") || RUNTIME_STATE_DIR + "/start-retry.pid";
const START_FAILURE_FILE = getenv("FORKOP_START_FAILURE_FILE") || RUNTIME_STATE_DIR + "/start.failure";
const START_RETRY_DELAY_SECONDS = getenv("FORKOP_START_RETRY_DELAY_SECONDS") || "30";
// A package upgrade can start Forkop while the previous process is still
// completing a list-content reload.  Use the same inter-process lock as
// reload_service() so that start never classifies that expected transient as
// an orphaned Xrust process.
const START_RUNTIME_LOCK_WAIT_SECONDS = getenv("FORKOP_START_RUNTIME_LOCK_WAIT_SECONDS") || "30";
const SERVICE_TRIGGER_SYNC_FILE = getenv("FORKOP_SERVICE_TRIGGER_SYNC_FILE") || RUNTIME_STATE_DIR + "/service-triggers.sync";
const INTERNAL_CONFIG_TRIGGER_GUARD = getenv("FORKOP_INTERNAL_CONFIG_TRIGGER_GUARD") || "/var/run/forkop.internal-config-change";
const CONFIG_CHANGE_REASON = getenv("FORKOP_CONFIG_CHANGE_REASON") || "on_config_change";
const CONFIG_BACKUP_ROOT = getenv("FORKOP_CONFIG_BACKUP_ROOT") || "/etc/forkop/backup-restore";
const CONFIG_BACKUP_JOURNAL = CONFIG_BACKUP_ROOT + "/pending/state.json";

const DNS_APPLY_UC = LIB_DIR + "/dns/apply.uc";
const UI_UC = LIB_DIR + "/service/ui.uc";
const BACKUP_UC = LIB_DIR + "/config/backup.uc";
const LIFECYCLE_UC = LIB_DIR + "/service/lifecycle.uc";
const STEERING_HELPER = "/usr/share/forkop/steering";

function shell_quote(value) {
    return "'" + replace(as_string(value), /'/g, "'\\''") + "'";
}

function shell_assignment(name, value) {
    print(as_string(name), "=", shell_quote(value), "\n");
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

function command_output_from_args(args) {
    return command_output(command_from_args(args) + " 2>/dev/null");
}

function command_success_from_args(args) {
    return command_status(command_from_args(args) + " >/dev/null 2>&1") == 0;
}

function command_status_from_args(args) {
    return command_status(command_from_args(args));
}

function module_args(module_path, args) {
    let result = [ "ucode", "-L", LIB_DIR, "--", module_path ];
    for (let arg in (type(args) == "array" ? args : []))
        push(result, arg);
    return result;
}

function module_command(module_path, args) {
    return "FORKOP_LIB=" + shell_quote(LIB_DIR) + " " +
        command_from_args(module_args(module_path, args));
}

// /usr/bin/forkop resolves the library itself when nothing hands it one.  Pass
// the directory this process already resolved so every level of the procd path
// agrees on one library instead of resolving it again.
function bin_args(args) {
    let result = [ "env", "FORKOP_LIB=" + LIB_DIR ];
    for (let arg in (type(args) == "array" ? args : []))
        push(result, arg);
    return result;
}

function module_status(module_path, args) {
    return command_status(module_command(module_path, args));
}

function module_output(module_path, args) {
    let result = command_capture(module_command(module_path, args));
    return result.status == 0 ? result.output : "";
}

function trim(value) {
    return replace(as_string(value), /^[ \t\r\n]+|[ \t\r\n]+$/g, "");
}

function numeric_text(value) {
    return match(as_string(value), /^[0-9]+$/) != null;
}

function current_epoch() {
    return as_string(int(clock()[0]));
}

function bool_text(value) {
    value = lc(as_string(value));
    return value == "1" || value == "true" || value == "yes" || value == "on";
}

function object_or_empty(value) {
    return type(value) == "object" ? value : {};
}

function option(section, key, fallback) {
    if (fallback == null)
        fallback = "";
    let value = object_or_empty(section)[key];
    if (value == null)
        return as_string(fallback);
    if (type(value) == "array")
        return join(" ", value);
    return as_string(value);
}

function file_exists(path) {
    return fs.stat(as_string(path)) != null;
}

function file_executable(path) {
    return command_success_from_args([ "test", "-x", as_string(path) ]);
}

function update_packet_steering(action) {
    if (file_executable(STEERING_HELPER) &&
        !command_success_from_args([ STEERING_HELPER, action ]) &&
        action == "restore" && file_exists("/var/run/forkop-steering.state"))
        warn("Could not restore the original NAPI affinity. Check Packet Steering.\n");
}

function unlink_file(path) {
    fs.unlink(as_string(path));
}

function ensure_parent_dir(path) {
    let dir = replace(as_string(path), /\/[^\/]*$/, "");
    if (dir == "" || dir == path)
        return true;
    return fs.mkdir(dir, 0755) || fs.stat(dir) != null;
}

function write_text_file(path, text) {
    return fs.writefile(as_string(path), as_string(text));
}

function first_line_value(path) {
    let data = fs.readfile(path);
    if (data == null)
        return "";

    let newline = index(data, "\n");
    return newline >= 0 ? substr(data, 0, newline) : data;
}

function config_file_hash(path) {
    let fields = split(trim(command_output_from_args([ "md5sum", as_string(path) ])), " ");
    return length(fields) > 0 ? as_string(fields[0]) : "";
}

function acquire_runtime_dir_lock(lock_dir, owner_pid) {
    return locks.acquire(lock_dir, owner_pid);
}

function acquire_runtime_dir_lock_wait(lock_dir, owner_pid, timeout) {
    timeout = int(timeout || 0);
    let started_at = int(current_epoch(), 10) || 0;

    while (!acquire_runtime_dir_lock(lock_dir, owner_pid)) {
        let now = int(current_epoch(), 10) || started_at;
        if (now - started_at >= timeout)
            return false;
        command_success_from_args([ "sleep", "1" ]);
    }

    return true;
}

function release_runtime_dir_lock(lock_dir) {
    locks.release(lock_dir);
}

function mark_pending_reload(path, reason) {
    path = as_string(path || PENDING_RELOAD_FILE);
    reason = as_string(reason || "pending");

    if (!ensure_parent_dir(path))
        return false;

    return write_text_file(path, "reason=" + reason + "\nupdated_at=" + current_epoch() + "\n");
}

function mark_start_retry(path, reason) {
    path = as_string(path || START_RETRY_FILE);
    reason = as_string(reason || "start_failed");

    if (!ensure_parent_dir(path))
        return false;

    return write_text_file(path, "reason=" + reason + "\nupdated_at=" + current_epoch() + "\n");
}

function clear_start_retry(path) {
    path = as_string(path || START_RETRY_FILE);
    if (file_exists(path))
        unlink_file(path);
}

function start_retry_pending(path) {
    return file_exists(as_string(path || START_RETRY_FILE));
}

function start_failure_blocks_retry(path) {
    return file_exists(as_string(path || START_FAILURE_FILE));
}

function scheduled_start_worker(path) {
    let record = match(first_line_value(path), /^([1-9][0-9]*) ([0-9]+)$/);
    if (!record || process_identity.start_ticks(record[1]) !== record[2])
        return null;
    let args = split(as_string(fs.readfile("/proc/" + record[1] + "/cmdline")), "\0");
    if (args[1] != "-c" || args[3] != "forkop-start-retry" || args[4] != path)
        return null;
    return process_identity.start_ticks(record[1]) === record[2] ? record[1] : null;
}

function cancel_scheduled_start_retry(path) {
    path = as_string(path || START_RETRY_PID_FILE);
    let pid = scheduled_start_worker(path);
    if (pid != null)
        command_success_from_args([ "kill", pid ]);
    if (file_exists(path))
        unlink_file(path);
}

function reset_start_retry() {
    clear_start_retry(START_RETRY_FILE);
    cancel_scheduled_start_retry(START_RETRY_PID_FILE);
}

function schedule_start_retry(path, delay_seconds) {
    path = as_string(path || START_RETRY_PID_FILE);
    delay_seconds = as_string(delay_seconds || START_RETRY_DELAY_SECONDS);
    if (!numeric_text(delay_seconds))
        delay_seconds = "30";

    if (scheduled_start_worker(path) != null)
        return true;
    if (file_exists(path))
        unlink_file(path);
    if (!ensure_parent_dir(path))
        return false;

    // Revoking or replacing the marker also cancels a sleeping retry when
    // its original shell could not be signalled (e.g. during an upgrade).
    let worker = command_from_args([ "sleep", delay_seconds ]) +
        '; read -r owner ticks < "$1" && [ "$owner" = "$$" ] || exit 0' +
        '; rm -f "$1"' +
        "; exec " + command_from_args([ SERVICE_INIT, "retry_start_on_wan_up" ]);
    let result = command_capture(command_from_args([ "sh", "-c", worker, "forkop-start-retry", path ]) +
        " </dev/null >/dev/null 2>&1 & echo $!");
    let pid = trim(result.output);
    let ticks = process_identity.start_ticks(pid);
    if (result.status != 0 || ticks == null)
        return false;

    return write_text_file(path, pid + " " + ticks + "\n");
}

function run_pending_reload_if_requested(path, init_script) {
    path = as_string(path || PENDING_RELOAD_FILE);
    init_script = as_string(init_script || SERVICE_INIT);

    if (!file_exists(path) && !file_exists(path + ".applying"))
        return true;

    command_success_from_args([ "logger", "-t", SERVICE_NAME, "[info] Applying pending Forkop reload" ]);
    // rc.common still owns procd_forkop.lock until this invocation returns.
    // Waiting for another init.d reload here deadlocks on that same lock.
    // Keep the marker until the detached reload acquires the runtime lock.
    if (system(shell_quote(init_script) + " reload pending </dev/null >/dev/null 2>&1 1000>&- &") != 0) {
        mark_pending_reload(path, "pending_handoff_failed");
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[warn] Pending Forkop reload handoff failed; request was retained" ]);
        return false;
    }

    return true;
}

function drain_pending_reload() {
    if (file_exists(CONFIG_BACKUP_JOURNAL) || file_exists(RELOAD_STOPPED_FILE) || locks.held(RELOAD_LOCK_DIR))
        return true;
    return run_pending_reload_if_requested(PENDING_RELOAD_FILE, SERVICE_INIT);
}

function schedule_pending_reload_retry(attempt) {
    let delay = 5 * attempt;
    let command = command_from_args([ "sleep", as_string(delay) ]) + " && exec " +
        command_from_args([ SERVICE_INIT, "reload", "pending-retry-" + attempt ]);
    return system(command_from_args([ "sh", "-c", command ]) +
        " </dev/null >/dev/null 2>&1 1000>&- &") == 0;
}

function uci_settings() {
    return object_or_empty(uci_core.get_all(CONFIG_NAME, "settings"));
}

function settings_from_fixture(path) {
    let data = fs.readfile(path);
    if (data == null)
        return {};
    try {
        data = json(data);
    }
    catch (e) {
        return {};
    }
    return object_or_empty(object_or_empty(data).settings);
}

function initd_service_trigger_sync_requested(path) {
    path = as_string(path);
    if (!file_exists(path))
        return false;

    let value = first_line_value(path);
    unlink_file(path);
    return value == "1";
}

function initd_guard_matches_current_config(guard_path, config_path, now_value) {
    let guard_timestamp = first_line_value(guard_path);
    if (!numeric_text(guard_timestamp))
        return false;

    now_value = now_value == null ? current_epoch() : as_string(now_value);
    if (!numeric_text(now_value))
        return true;

    if (int(now_value, 10) - int(guard_timestamp, 10) > 30)
        return false;

    let data = fs.readfile(guard_path);
    if (data == null)
        return false;

    let lines = split(data, "\n");
    let guard_hash = length(lines) > 1 ? as_string(lines[1]) : "";
    if (guard_hash == "")
        return false;

    return guard_hash == config_file_hash(config_path);
}

function initd_should_skip_internal_config_reload(reason, guard_path, config_path, expected_reason, now_value) {
    if (as_string(reason) != as_string(expected_reason || CONFIG_CHANGE_REASON))
        return false;
    if (!file_exists(as_string(guard_path)))
        return false;

    let matches = initd_guard_matches_current_config(guard_path, config_path, now_value);
    unlink_file(guard_path);
    return matches;
}

function initd_should_restore_dnsmasq_on_start_from_value(reason, shutdown_correctly) {
    if (as_string(reason) == "triggered")
        return false;

    shutdown_correctly = as_string(shutdown_correctly);
    if (shutdown_correctly == "")
        shutdown_correctly = "1";
    return shutdown_correctly == "0";
}

function initd_should_ignore_config_change_reload(reason, expected_reason, runtime_running, service_enabled) {
    return as_string(reason) == as_string(expected_reason || CONFIG_CHANGE_REASON) &&
        !bool_text(runtime_running);
}

function initd_should_queue_config_change_reload(reason, expected_reason, runtime_running, active_service_action) {
    return as_string(reason) == as_string(expected_reason || CONFIG_CHANGE_REASON) &&
        !bool_text(runtime_running) &&
        as_string(active_service_action) != "";
}

function restore_dnsmasq_failsafe() {
    if (!file_exists(DNS_APPLY_UC))
        return 0;
    return module_status(DNS_APPLY_UC, [ "failsafe-restore" ]);
}

function owner_pid_value() {
    // Do not obtain $PPID through fs.popen()/a shell command: that yields the
    // short-lived popen child, not this ucode worker.  Once that child exits,
    // UI job cleanup treats the still-running service transition as stale.
    let stat = as_string(fs.readfile("/proc/self/stat"));
    let separator = index(stat, " ");
    let pid = separator > 0 ? substr(stat, 0, separator) : "";
    return match(pid, /^[0-9]+$/) != null ? pid : "0";
}

function begin_external_service_action(action, source, owner_pid) {
    if (as_string(getenv("FORKOP_UI_ACTION_TRACKED") || "0") == "1")
        return "";
    if (!file_exists(UI_UC))
        return "";

    let job_id = trim(module_output(UI_UC, [ "service-action-begin-if-idle", action, source || "initd" ]));
    if (job_id != "") {
        // start_service() may be detached from procd while the rc.common
        // wrapper which supplied owner_pid exits immediately.  The ucode
        // worker is the process that really owns the complete transition;
        // tracking the short-lived wrapper makes LuCI mark the action stale
        // and briefly expose a second Start button during package restore.
        module_status(UI_UC, [ "service-action-update-pid", job_id, owner_pid_value() ]);
    }

    return job_id;
}

function finish_external_service_action(action, job_id, status) {
    if (as_string(job_id) == "" || !file_exists(UI_UC))
        return 0;
    return module_status(UI_UC, [ "service-action-finish-after-command", action, job_id, as_string(status) ]);
}

function runtime_status_object() {
    let data = command_output_from_args(bin_args([ BIN_PATH, "get_status" ]));
    try {
        data = json(data);
    }
    catch (e) {
        return {};
    }
    return object_or_empty(data);
}

function runtime_is_running() {
    return bool_text(runtime_status_object().running);
}

function status_service() {
    if (runtime_is_running()) {
        print("running\n");
        return 0;
    }

    print("not running\n");
    return 1;
}

function service_is_enabled() {
    return file_exists("/etc/rc.d/S99" + SERVICE_NAME);
}

function retry_start_on_wan_up_action(runtime_running_value, service_enabled_value, retry_pending_value) {
    if (bool_text(runtime_running_value))
        return "skip_running";
    if (!bool_text(service_enabled_value))
        return "skip_disabled";
    if (!bool_text(retry_pending_value))
        return "skip_no_retry";
    return "start";
}

function retry_start_on_wan_up(owner_pid) {
    let action = retry_start_on_wan_up_action(
        runtime_is_running() ? "1" : "0",
        service_is_enabled() ? "1" : "0",
        start_retry_pending(START_RETRY_FILE) ? "1" : "0"
    );

    if (action == "skip_running" || action == "skip_disabled") {
        clear_start_retry(START_RETRY_FILE);
        return 0;
    }

    if (action != "start")
        return 0;

    command_success_from_args([ "logger", "-t", SERVICE_NAME, "[info] Retrying failed Forkop start after WAN came up" ]);
    // A failed cold start has no Forkop runtime to tear down. Re-enter the
    // guarded start path so foreign/ambiguous Xrust processes remain
    // untouched instead of using restart's destructive stop phase.
    let status = command_status_from_args([ SERVICE_INIT, "start", "triggered" ]);
    if (status == 0)
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[info] Forkop recovered automatically after a failed start" ]);
    else
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[error] Forkop automatic recovery attempt failed; see the preceding startup logs" ]);
    return status;
}

function badwan_interface_monitored(settings, interface_name) {
    settings = object_or_empty(settings);
    if (option(settings, "enable_badwan_interface_monitoring", "") != "1")
        return false;

    let interfaces = split(replace(trim(option(settings, "badwan_monitored_interfaces", "")), /[ \t\r\n]+/g, " "), " ");
    for (let iface in interfaces)
        if (trim(iface) == interface_name)
            return true;
    return false;
}

// netifd flushes every ip rule when it starts and the devices it takes down
// lose their routes, so a network restart can leave the core and the nft table
// running with nothing routing to them. That is not a failed start and must
// not be answered with one.
function wan_up_restore_routing_action(runtime_running_value, service_enabled_value) {
    if (bool_text(runtime_running_value))
        return "skip_running";
    if (!bool_text(service_enabled_value))
        return "skip_disabled";
    return "restore_routing";
}

// Lifecycle decides under its own lock whether anything is missing, and leaves
// the core alone either way.
function restore_lost_routing() {
    return module_status(LIFECYCLE_UC, [ "restore-routing" ]) == 0;
}

function wan_up_action(runtime_running_value, service_enabled_value, retry_pending_value, monitoring_value, routing_restored_value) {
    if (bool_text(runtime_running_value) || bool_text(routing_restored_value))
        return bool_text(monitoring_value) ? "reload" : "skip_running";
    return retry_start_on_wan_up_action(runtime_running_value, service_enabled_value, retry_pending_value);
}

function handle_wan_up(owner_pid, interface_name) {
    let settings = uci_settings();
    interface_name = as_string(interface_name) || "wan";
    let monitored = badwan_interface_monitored(settings, interface_name);
    if (interface_name != "wan" && !monitored)
        return 0;

    let running = runtime_is_running() ? "1" : "0";
    let enabled = service_is_enabled() ? "1" : "0";
    let restored = wan_up_restore_routing_action(running, enabled) == "restore_routing" &&
        restore_lost_routing() ? "1" : "0";
    let action = wan_up_action(
        running,
        enabled,
        start_retry_pending(START_RETRY_FILE) ? "1" : "0",
        monitored ? "1" : "0",
        restored
    );

    if (action == "reload") {
        reset_start_retry();
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[info] Reloading Forkop after monitored WAN came up" ]);
        return command_status_from_args([ SERVICE_INIT, "reload", "badwan_interface_up" ]);
    }

    if (action == "skip_running") {
        reset_start_retry();
        return 0;
    }

    return retry_start_on_wan_up(owner_pid);
}

function active_service_action_value() {
    if (!file_exists(UI_UC))
        return "";

    return trim(module_output(UI_UC, [ "active-service-action" ]));
}

function ui_action_tracked() {
    return as_string(getenv("FORKOP_UI_ACTION_TRACKED") || "0") == "1";
}

function start_plan_value(reason, owner_pid, settings, bin_ok) {
    settings = object_or_empty(settings);
    let job_id = begin_external_service_action("start", "initd", owner_pid);
    bin_ok = bin_ok == null ? file_executable(BIN_PATH) : bool_text(bin_ok);

    if (!bin_ok) {
        restore_dnsmasq_failsafe();
        finish_external_service_action("start", job_id, 1);
    }

    return {
        job_id,
        bin_ok
    };
}

function start_plan(reason, owner_pid, settings, bin_ok) {
    let plan = start_plan_value(reason, owner_pid, settings, bin_ok);
    shell_assignment("INITD_UI_JOB_ID", plan.job_id);
    shell_assignment("INITD_BIN_OK", plan.bin_ok ? "1" : "0");
}

function recover_configuration_before_start(owner) {
    if (!file_exists(CONFIG_BACKUP_JOURNAL))
        return 0;

    // At boot or a cold manual start, the normal startup below will apply
    // the recovered settings. Keep the journal for explicit runtime recovery
    // when an interrupted import may have left a live candidate process.
    if (trim(module_output(LIB_DIR + "/service/state.uc", [ "sing-box-process-count" ])) != "0") {
        command_success_from_args([ "logger", "-t", SERVICE_NAME,
            "[error] Interrupted Forkop configuration import requires recovery before starting or reloading the service" ]);
        return 1;
    }

    let status = module_status(BACKUP_UC, [ "recover", "--runtime-lock-held", owner, "--before-start" ]);
    if (status != 0)
        command_success_from_args([ "logger", "-t", SERVICE_NAME,
            "[error] Failed to recover the previous Forkop configuration; startup was refused" ]);
    return status;
}

function recover_configuration_at_boot() {
    if (!file_exists(CONFIG_BACKUP_JOURNAL))
        return 0;
    let owner = owner_pid_value();
    if (!acquire_runtime_dir_lock_wait(RELOAD_LOCK_DIR, owner, START_RUNTIME_LOCK_WAIT_SECONDS))
        return 1;
    let status = recover_configuration_before_start(owner);
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    return status;
}

function acquire_start_lock() {
    // The worker can outlive the rc.common shell at boot. The lock must
    // belong to this live worker, not to its already-exited launcher.
    let owner = owner_pid_value();
    if (!acquire_runtime_dir_lock_wait(RELOAD_LOCK_DIR, owner, START_RUNTIME_LOCK_WAIT_SECONDS)) {
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[warn] Forkop start deferred because a runtime reload did not finish in time" ]);
        return false;
    }
    if (recover_configuration_before_start(owner) == 0)
        return true;
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    return false;
}

function start_service(reason, owner_pid) {
    print("Start Forkop\n");
    if (!acquire_start_lock())
        return 1;

    let plan = start_plan_value(reason, owner_pid, uci_settings(), null);
    if (!plan.bin_ok) {
        release_runtime_dir_lock(RELOAD_LOCK_DIR);
        return 1;
    }

    if (!file_exists(LIFECYCLE_UC)) {
        restore_dnsmasq_failsafe();
        finish_external_service_action("start", plan.job_id, 1);
        release_runtime_dir_lock(RELOAD_LOCK_DIR);
        return 1;
    }

    // Both the CLI and init.d enter here. Keep the lock through lifecycle
    // startup without re-entering the public CLI dispatcher.
    let status = module_status(LIFECYCLE_UC, [ "start" ]);
    if (status == 0)
        update_packet_steering("apply");
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    if (status == 0)
        reset_start_retry();
    else if (start_failure_blocks_retry(START_FAILURE_FILE)) {
        reset_start_retry();
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[error] Forkop startup retry suppressed because the failure requires configuration or operator action; see the fatal startup error in LuCI logs" ]);
    }
    else {
        mark_start_retry(START_RETRY_FILE, as_string(reason) == "triggered" ? "wan_retry_failed" : "start_failed");
        schedule_start_retry(START_RETRY_PID_FILE, START_RETRY_DELAY_SECONDS);
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[warn] Forkop start failed; scheduled an automatic retry" ]);
    }
    finish_external_service_action("start", plan.job_id, status);
    // lifecycle.start leaves reload.pending intact because this action owns
    // reload.lock. Hand it off only after completing the start action; the
    // pending reload then schedules one latency worker for its final proxy set.
    if (status == 0 && active_service_action_value() == "")
        run_pending_reload_if_requested(PENDING_RELOAD_FILE, SERVICE_INIT);
    return status;
}

function main_service() {
    if (!acquire_start_lock())
        return 1;

    let status = module_status(LIFECYCLE_UC, [ "main" ]);
    if (status == 0)
        update_packet_steering("apply");
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    if (status == 0)
        drain_pending_reload();
    return status;
}

function restart_service(owner_pid, deleted_only) {
    if (!acquire_start_lock())
        return 1;
    // A concurrent stop, update or procd respawn may have won the lock
    // since the watchdog observed the old executable.
    if (deleted_only && module_status(LIB_DIR + "/service/state.uc", [ "sing-box-deleted-owned-service-runtime" ]) != 0) {
        release_runtime_dir_lock(RELOAD_LOCK_DIR);
        return 1;
    }
    reset_start_retry();
    let job_id = begin_external_service_action("restart", "initd", owner_pid);
    // Public CLI restart shares this lock with UCI/subscription reloads.
    // Invoke the lifecycle directly to avoid re-entering this dispatcher.
    let status = command_status_from_args([
        "env", "FORKOP_LIB=" + LIB_DIR, "FORKOP_UI_ACTION_TRACKED=1",
        "ucode", "-L", LIB_DIR, LIB_DIR + "/service/lifecycle.uc", "restart"
    ]);
    if (status == 0)
        update_packet_steering("apply");
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    finish_external_service_action("restart", job_id, status);
    if (status == 0 && active_service_action_value() == "")
        run_pending_reload_if_requested(PENDING_RELOAD_FILE, SERVICE_INIT);
    return status;
}

function stop_finish(job_id, status) {
    status = int(status || 0);
    // Exit 2 means lifecycle refused an ambiguous process owner before any
    // teardown. Keep DNS with the still-running dataplane in that case.
    if (status != 0 && status != 2)
        restore_dnsmasq_failsafe();
    finish_external_service_action("stop", job_id, status);
    return status;
}

function stop_service(owner_pid) {
    if (!acquire_runtime_dir_lock_wait(RELOAD_LOCK_DIR, owner_pid_value(), START_RUNTIME_LOCK_WAIT_SECONDS))
        return 1;
    reset_start_retry();
    let job_id = begin_external_service_action("stop", "initd", owner_pid);
    if (!file_executable(BIN_PATH)) {
        restore_dnsmasq_failsafe();
        finish_external_service_action("stop", job_id, 1);
        release_runtime_dir_lock(RELOAD_LOCK_DIR);
        return 1;
    }

    let status = module_status(LIFECYCLE_UC, [ "stop" ]);
    if (status == 0)
        update_packet_steering("restore");
    status = stop_finish(job_id, status);
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    return status;
}

function reload_begin_value(reason, owner_pid, runtime_running_value, service_enabled_value, active_service_action) {
    reason = as_string(reason);

    if (initd_should_skip_internal_config_reload(
        reason,
        INTERNAL_CONFIG_TRIGGER_GUARD,
        CONFIG_FILE,
        CONFIG_CHANGE_REASON,
        null
    )) {
        return { action: "skip", job_id: "" };
    }

    active_service_action = active_service_action == null ? active_service_action_value() : as_string(active_service_action);
    if (reason == "pending" && active_service_action != "" && !ui_action_tracked())
        return { action: "skip", job_id: "" };

    if (reason != "pending") {
        let running = runtime_running_value == null ? runtime_is_running() : bool_text(runtime_running_value);
        let enabled = service_enabled_value == null ? service_is_enabled() : bool_text(service_enabled_value);

        if (initd_should_queue_config_change_reload(reason, CONFIG_CHANGE_REASON, running, active_service_action)) {
            mark_pending_reload(PENDING_RELOAD_FILE, reason);
            return { action: "skip", job_id: "" };
        }

        if (initd_should_ignore_config_change_reload(reason, CONFIG_CHANGE_REASON, running, enabled))
            return { action: "skip", job_id: "" };
    }

    if (!acquire_runtime_dir_lock(RELOAD_LOCK_DIR, owner_pid_value())) {
        if (reason != "pending") {
            if (!mark_pending_reload(PENDING_RELOAD_FILE, reason || "reload_busy"))
                return { action: "error", job_id: "" };
            // The previous owner may have released the lock before the
            // marker was published. Recheck so either side can hand it off.
            drain_pending_reload();
        }
        return { action: "skip", job_id: "" };
    }

    if (reason == "pending" && file_exists(RELOAD_STOPPED_FILE)) {
        release_runtime_dir_lock(RELOAD_LOCK_DIR);
        return { action: "skip", job_id: "" };
    }

    // Claim only under the runtime lock. An abandoned claim is replayable,
    // and newer requests can still use the original path during the reload.
    if ((reason == "pending" || reason == "list-content") &&
        !fs.rename(PENDING_RELOAD_FILE, CLAIMED_RELOAD_FILE) && !file_exists(CLAIMED_RELOAD_FILE)) {
        if (reason == "pending" || !mark_pending_reload(CLAIMED_RELOAD_FILE, reason)) {
            release_runtime_dir_lock(RELOAD_LOCK_DIR);
            return { action: reason == "pending" ? "skip" : "error", job_id: "" };
        }
    }

    unlink_file(SERVICE_TRIGGER_SYNC_FILE);
    let job_id = begin_external_service_action("reload", "initd", owner_pid);
    return { action: "run", job_id };
}

function reload_finish_value(reason, job_id, status, retry_attempt) {
    status = int(status || 0);
    let sync = status == 0 && initd_service_trigger_sync_requested(SERVICE_TRIGGER_SYNC_FILE);
    let claimed = reason == "pending" || reason == "list-content";
    let failed_pending = claimed && status != 0;
    if (claimed) {
        // ln cannot overwrite a newer request. Keep the claimed file if a
        // filesystem error prevented us from restoring the pending path.
        if (!failed_pending || file_exists(PENDING_RELOAD_FILE) ||
            command_success_from_args([ "ln", CLAIMED_RELOAD_FILE, PENDING_RELOAD_FILE ]))
            unlink_file(CLAIMED_RELOAD_FILE);
    }
    release_runtime_dir_lock(RELOAD_LOCK_DIR);
    finish_external_service_action("reload", job_id, status);
    if (failed_pending) {
        let next_attempt = int(retry_attempt || 0) + 1;
        let retry_scheduled = next_attempt <= PENDING_RELOAD_MAX_RETRIES &&
            schedule_pending_reload_retry(next_attempt);
        command_success_from_args([ "logger", "-t", SERVICE_NAME, retry_scheduled
            ? "[warn] Pending Forkop reload failed; retry scheduled"
            : "[warn] Pending Forkop reload failed; request retained for a later transition" ]);
    }
    else if (active_service_action_value() == "")
        run_pending_reload_if_requested(PENDING_RELOAD_FILE, SERVICE_INIT);
    return { status, sync };
}

function reload_service(reason, owner_pid) {
    if (reason == "lan-api-address" && (file_exists(RELOAD_STOPPED_FILE) ||
        clash_api.local_request_address() == clash_api.listen_address() ||
        module_status(LIB_DIR + "/service/state.uc", [ "sing-box-service-running" ]) != 0))
        return 0;
    let retry = match(as_string(reason), /^pending-retry-([1-3])$/);
    if (retry != null)
        reason = "pending";
    if (reason == "pending" && file_exists(UI_UC) &&
        module_status(UI_UC, [ "package-upgrade-transition-active" ]) == 0)
        return 0;
    // Queueing must never report success for ambiguous process ownership.
    // Preserve the active policy and the lifecycle's public rejection contract.
    if (module_status(LIB_DIR + "/service/state.uc", [ "sing-box-process-conflict" ]) == 0) {
        command_success_from_args([ "logger", "-t", SERVICE_NAME, "[fatal] Refusing Forkop reload: Xrust process ownership is ambiguous; preserving the existing runtime" ]);
        return 1;
    }
    let plan = reload_begin_value(reason, owner_pid, null, null);
    if (plan.action == "error")
        return 1;
    if (plan.action != "run") {
        // A list worker must distinguish an accepted queued request from a
        // completed lifecycle. The init.d shell intentionally ignores this
        // token for ordinary callers, while the worker retains its durable
        // list-content apply marker until lifecycle consumes it.
        if (as_string(reason) == "list-content")
            print("queued\n");
        return 0;
    }

    if (file_exists(CONFIG_BACKUP_JOURNAL)) {
        command_success_from_args([ "logger", "-t", SERVICE_NAME,
            "[error] Interrupted Forkop configuration import requires recovery before reloading the service" ]);
        return reload_finish_value(reason, plan.job_id, 1, retry == null ? 0 : int(retry[1])).status;
    }

    // Public CLI reload enters this same lock/queue path. Invoke lifecycle
    // directly here, after acquiring the lock, to avoid re-entering initd.
    let status = command_status(command_from_args([ "env", "FORKOP_LIB=" + LIB_DIR, "FORKOP_UI_ACTION_TRACKED=1",
        "ucode", "-L", LIB_DIR, LIB_DIR + "/service/lifecycle.uc", "reload", reason ]) + " >/dev/null 2>&1");
    let finish = reload_finish_value(reason, plan.job_id, status, retry == null ? 0 : int(retry[1]));
    if (finish.sync)
        print("sync\n");
    return finish.status;
}

function trigger_rows(settings) {
    settings = object_or_empty(settings);
    let badwan_enabled = option(settings, "enable_badwan_interface_monitoring", "") == "1";
    let badwan_interfaces = split(replace(trim(option(settings, "badwan_monitored_interfaces", "")), /[ \t\r\n]+/g, " "), " ");
    let delay = option(settings, "badwan_reload_delay", "2000");
    if (delay == "")
        delay = "2000";

    let rows = [
        [ "delay", delay ],
        [ "config", "config.change", CONFIG_NAME, SERVICE_INIT, "reload", CONFIG_CHANGE_REASON ],
        [ "interface", "interface.*.up", "wan", SERVICE_INIT, "handle_wan_up", "" ],
        // The stock steering service waits 1 second after interface events.
        // Give these independent callbacks time to run after its reload.
        [ "steering-delay", "3000" ],
        [ "steering-config", "config.change", "network", STEERING_HELPER, "event", "" ],
        [ "steering-config", "config.change", "firewall", STEERING_HELPER, "event", "" ],
        [ "steering-raw", "interface.*", "-", STEERING_HELPER, "event", "" ]
    ];
    if (!badwan_enabled || index(badwan_interfaces, "lan") < 0)
        push(rows, [ "interface", "interface.*", "lan", SERVICE_INIT, "reload", "lan-api-address" ]);

    if (badwan_enabled) {
        for (let iface in badwan_interfaces) {
            iface = trim(iface);
            if (iface == "" || iface == "wan")
                continue;
            push(rows, [ "interface", "interface.*.up", iface, SERVICE_INIT, "handle_wan_up", iface ]);
        }
    }
    return rows;
}

function trigger_plan(settings) {
    for (let row in trigger_rows(settings))
        print(join("\t", row), "\n");
}

function sync_backup_service_triggers() {
    let triggers = [];
    let delay = 0;
    let steering_delay = 0;
    for (let row in trigger_rows(uci_settings())) {
        if (row[0] == "delay") {
            delay = int(row[1]);
            continue;
        }
        if (row[0] == "steering-delay") {
            steering_delay = int(row[1]);
            continue;
        }
        let command = [ "run_script", row[3], row[4] ];
        if (row[5] != "")
            push(command, row[5]);
        if (row[0] == "steering-raw") {
            push(triggers, [ row[1], [ command ], steering_delay ]);
            continue;
        }
        let is_steering = row[0] == "steering-config";
        let selector = row[0] == "config" || is_steering ? "package" : "interface";
        let trigger = [ row[1], [ "if", [ "eq", selector, row[2] ], command ] ];
        let trigger_delay = is_steering ? steering_delay : delay;
        if (trigger_delay > 0)
            push(trigger, trigger_delay);
        push(triggers, trigger);
    }

    let status = command_status(command_from_args([ "ubus", "call", "service", "set",
        sprintf("%J", { name: SERVICE_NAME, triggers }) ]) + " >/dev/null 2>&1");
    if (status == 0)
        initd_service_trigger_sync_requested(SERVICE_TRIGGER_SYNC_FILE);
    return status;
}

let mode = ARGV[0] || "";

if (mode == "restore-dnsmasq-failsafe")
    exit(restore_dnsmasq_failsafe());
else if (mode == "status-service")
    exit(status_service());
else if (mode == "retry-start-on-wan-up")
    exit(retry_start_on_wan_up(ARGV[1]));
else if (mode == "handle-wan-up")
    exit(handle_wan_up(ARGV[1], ARGV[2]));
else if (mode == "retry-start-on-wan-up-action")
    print(retry_start_on_wan_up_action(ARGV[1], ARGV[2], ARGV[3]), "\n");
else if (mode == "wan-up-action")
    print(wan_up_action(ARGV[1], ARGV[2], ARGV[3], ARGV[4], ARGV[5]), "\n");
else if (mode == "wan-up-restore-routing-action")
    print(wan_up_restore_routing_action(ARGV[1], ARGV[2]), "\n");
else if (mode == "mark-start-retry")
    exit(mark_start_retry(ARGV[1], ARGV[2]) ? 0 : 1);
else if (mode == "clear-start-retry")
    clear_start_retry(ARGV[1]);
else if (mode == "start-retry-pending")
    exit(start_retry_pending(ARGV[1]) ? 0 : 1);
else if (mode == "start-failure-blocks-retry")
    exit(start_failure_blocks_retry(ARGV[1]) ? 0 : 1);
else if (mode == "schedule-start-retry")
    exit(schedule_start_retry(ARGV[1], ARGV[2]) ? 0 : 1);
else if (mode == "cancel-scheduled-start-retry")
    cancel_scheduled_start_retry(ARGV[1]);
else if (mode == "start-plan")
    start_plan(ARGV[1], ARGV[2], uci_settings(), null);
else if (mode == "start-service")
    exit(start_service(ARGV[1], ARGV[2]));
else if (mode == "main-service")
    exit(main_service());
else if (mode == "start-plan-fixture") {
    let settings = {
        shutdown_correctly: ARGV[2],
        enable_badwan_interface_monitoring: ARGV[3],
        badwan_monitored_interfaces: ARGV[4]
    };
    start_plan(ARGV[1], ARGV[5] || "0", settings, ARGV[6] == null ? "1" : ARGV[6]);
}
else if (mode == "stop-service")
    exit(stop_service(ARGV[1]));
else if (mode == "restart-service")
    exit(restart_service(ARGV[1]));
else if (mode == "restart-deleted-service")
    exit(restart_service(owner_pid_value(), true));
else if (mode == "reload-begin-fixture") {
    let plan = reload_begin_value(ARGV[1], ARGV[2] || "0", ARGV[3], ARGV[4], ARGV[5]);
    shell_assignment("INITD_RELOAD_ACTION", plan.action);
    if (plan.action == "run")
        shell_assignment("INITD_UI_JOB_ID", plan.job_id);
    exit(plan.action == "run" ? 0 : 1);
}
else if (mode == "reload-service")
    exit(reload_service(ARGV[1], ARGV[2]));
else if (mode == "drain-pending-reload")
    exit(drain_pending_reload() ? 0 : 1);
else if (mode == "recover-configuration-at-boot")
    exit(recover_configuration_at_boot());
else if (mode == "sync-backup-service-triggers")
    exit(sync_backup_service_triggers());
else if (mode == "trigger-plan")
    trigger_plan(uci_settings());
else if (mode == "trigger-plan-fixture")
    trigger_plan(settings_from_fixture(ARGV[1]));
else if (mode == "initd-service-trigger-sync-requested")
    exit(initd_service_trigger_sync_requested(ARGV[1]) ? 0 : 1);
else if (mode == "initd-guard-matches-current-config")
    exit(initd_guard_matches_current_config(ARGV[1], ARGV[2], ARGV[3]) ? 0 : 1);
else if (mode == "initd-should-skip-internal-config-reload")
    exit(initd_should_skip_internal_config_reload(ARGV[1], ARGV[2], ARGV[3], ARGV[4], ARGV[5]) ? 0 : 1);
else if (mode == "initd-should-restore-dnsmasq-on-start-fixture")
    exit(initd_should_restore_dnsmasq_on_start_from_value(ARGV[1], ARGV[2]) ? 0 : 1);
else if (mode == "initd-should-ignore-config-change-reload")
    exit(initd_should_ignore_config_change_reload(ARGV[1], ARGV[2], ARGV[3], ARGV[4]) ? 0 : 1);
else if (mode == "initd-should-queue-config-change-reload")
    exit(initd_should_queue_config_change_reload(ARGV[1], ARGV[2], ARGV[3], ARGV[4]) ? 0 : 1);
else {
    warn("Usage: service/initd.uc <operation> ...\n");
    exit(1);
}
