#!/usr/bin/env ucode

let fs = require("fs");
let common = require("core.common");
let constants = require("core.constants");
let locks = require("core.locks");
let uci_core = require("core.uci");
let health = require("core.runtime_health");
let xrust = require("xrust.binary");
let format = require("config.backup_format");

const LIB = getenv("FORKOP_LIB") || "/usr/lib/forkop";
const CONFIG_DIR = getenv("FORKOP_UCI_CONFIG_DIR") || "/etc/config";
const CONFIG = CONFIG_DIR + "/forkop";
const SAVE_DIR = getenv("FORKOP_UCI_SAVE_DIR") || "/tmp/.uci";
const RUN = getenv("FORKOP_RUNTIME_STATE_DIR") || "/var/run/forkop";
const RELOAD_LOCK = getenv("FORKOP_RELOAD_LOCK_DIR") || "/var/run/forkop.reload.lock";
const SUBSCRIPTION_LOCK = getenv("FORKOP_SUBSCRIPTION_UPDATE_LOCK_DIR") || RUN + "/subscription-update.lock";
const COMPONENT_LOCK = getenv("UPDATES_LOCK_DIR") || RUN + "/component-action.lock";
const STORE = getenv("FORKOP_CONFIG_BACKUP_ROOT") || "/etc/forkop/backup-restore";
const PENDING = STORE + "/pending";
const FINISHED = STORE + "/finished";
const ASSET_ROOT = getenv("FORKOP_CONFIG_BACKUP_ASSET_ROOT") || "/etc/forkop/backup-assets";
const ASSETS = ASSET_ROOT + "/imported";
const BINDINGS = getenv("FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR") || "/etc/forkop/subscription-cache";
const SUBSCRIPTIONS = constants.TMP_SUBSCRIPTION_FOLDER;
const OWNER = fs.readlink("/proc/self");
const DIRECTORIES = [ ASSETS, BINDINGS, SUBSCRIPTIONS ];
const STATE = PENDING + "/state.json";
const PREVIOUS = PENDING + "/previous";
const CANDIDATE = PENDING + "/candidate";
const RUNTIME = PENDING + "/runtime";
const CONFIG_REPLACEMENT = CONFIG_DIR + "/.forkop-backup-replacement";

function failed(reason, status) {
    return { ok: false, status: status || "rejected", reason };
}

function result(status) {
    return { ok: true, status };
}

function capture(command) {
    let pipe = fs.popen(command, "r");
    if (!pipe)
        return null;
    let output = pipe.read("all");
    return pipe.close() == 0 ? trim(output || "") : null;
}

function run(args) {
    return system([ "sh", "-c", 'exec "$@" </dev/null >/dev/null 2>&1', "forkop-backup", ...args ]) == 0;
}

function module_success(path, args, env) {
    return run([ "env", ...(env || []), "ucode", "-L", LIB, LIB + "/" + path, ...args ]);
}

function parent(path) {
    let slash = rindex(path, "/");
    return slash < 0 ? "." : substr(path, 0, slash) || "/";
}

function quote(value) {
    return "'" + replace(value, /'/g, "'\\''") + "'";
}

function new_directory(template) {
    return capture("mktemp -d " + quote(template) + " 2>/dev/null");
}

function remove_directory(path) {
    let stat = fs.lstat(path);
    return !stat || (stat.type == "directory" && run([ "rm", "-rf", "--", path ]));
}

function private_directory(path) {
    let existing = fs.lstat(path);
    return existing ? existing.type == "directory" && existing.uid == 0 && existing.mode == 0700 : fs.mkdir(path, 0700);
}

function ensure_parent(path) {
    return run([ "mkdir", "-p", "--", parent(path) ]);
}

function lock_owned(path, owner) {
    let data = fs.readfile(path + "/pid");
    return data != null && trim(data) == owner && locks.held(path);
}

function upgrade_active() {
    return module_success("service/ui.uc", [ "package-upgrade-transition-active" ]);
}

function unexpected_failure() {
    return failed("operation_failed", fs.lstat(PENDING) ? "recovery_required" : "rejected");
}

function with_locks(worker) {
    if (!run([ "mkdir", "-p", "--", RUN ]))
        return failed("lock_unavailable");

    let held = [];
    let outcome = failed("forkop_busy");
    try {
        for (let path in [ COMPONENT_LOCK, RELOAD_LOCK, SUBSCRIPTION_LOCK ]) {
            if (!locks.acquire(path, OWNER))
                break;
            push(held, path);
        }
        if (length(held) == 3 && !upgrade_active())
            outcome = worker();
    }
    catch (e) {
        outcome = unexpected_failure();
    }
    let drain_reload = index(held, RELOAD_LOCK) >= 0;
    while (length(held))
        locks.release(pop(held));
    if (drain_reload)
        module_success("service/initd.uc", [ "drain-pending-reload" ]);
    return outcome;
}

function validate_interfaces(config_dir, save_dir) {
    let cursor = require("uci").cursor(config_dir, save_dir, "");
    if (!cursor.load("forkop"))
        return false;
    let settings = cursor.get_all("forkop", "settings") || {};
    let devices = settings.source_network_interfaces || [ "br-lan" ];
    if (type(devices) != "array")
        devices = split(devices, /\s+/);
    if (common.bool_option(settings, "enable_output_network_interface", false))
        push(devices, settings.output_network_interface);

    for (let device in devices)
        if (type(device) != "string" || match(device, /^[A-Za-z0-9_.-]+$/) == null ||
            device == "." || device == ".." || !fs.stat("/sys/class/net/" + device))
            return false;
    return true;
}

function prepare_file(path, work) {
    let candidate = format.prepare(path, work, CONFIG_DIR, ASSETS);
    if (!candidate.ok)
        return failed(candidate.reason);

    let save = work + "/uci-save";
    if (!fs.mkdir(save, 0700))
        return failed("staging_failed");
    let env = [ "FORKOP_UCI_CONFIG_DIR=" + work, "FORKOP_UCI_SAVE_DIR=" + save, "FORKOP_UCI_CONFIG_DIR2=" ];
    if (!module_success("config/migration.uc", [ "migrate-staged" ], env) ||
        !module_success("config/validator.uc", [ "validate-runtime" ], env))
        return failed("invalid_configuration");
    if (!validate_interfaces(work, save))
        return failed("interface_unavailable");
    return candidate;
}

function summary(status, candidate) {
    return { ...result(status), source_version: candidate.source_version,
        source_edition: candidate.source_edition, assets: candidate.assets, bindings: candidate.bindings };
}

function export_file(path, work) {
    if (fs.lstat(PENDING))
        return failed("pending_import", "recovery_required");
    if (!path || fs.lstat(path))
        return failed("output_unavailable");
    let value = format.create(CONFIG_DIR, BINDINGS, work, constants.FORKOP_VERSION);
    if (!value.ok)
        return failed(value.reason);

    let temporary = capture("mktemp -- " + quote(parent(path) + "/.forkop-backup.XXXXXX") + " 2>/dev/null");
    if (!temporary)
        return failed("output_unavailable");
    let target = substr(path, 0, 1) == "-" ? "./" + path : path;
    let saved = common.write_private_file(temporary, value.backup) != null && run([ "ln", "-T", temporary, target ]);
    fs.unlink(temporary);
    return saved ? summary("exported", { ...value, source_version: constants.FORKOP_VERSION }) : failed("output_unavailable");
}

function displaced(path) {
    return path + ".forkop-config-backup-previous";
}

function boot_id() {
    return trim(fs.readfile("/proc/sys/kernel/random/boot_id") || "");
}

function read_state() {
    let state = common.read_json_file(STATE);
    return (state?.version == 1 || state?.version == 2) && type(state.active) == "bool" && type(state.present) == "array" &&
        length(state.present) == length(DIRECTORIES) && type(state.mode) == "int" && type(state.boot) == "string" &&
        (state.phase == "done" || (state.version == 1 ? state.phase == "pending" :
            state.phase == "staged" || state.phase == "publishing")) ? state : null;
}

function build_journal(directory, candidate, original, original_stat, running, runtime_paths) {
    let present = [];
    for (let path in DIRECTORIES) {
        let existing = fs.lstat(path);
        if ((existing && existing.type != "directory") || fs.lstat(displaced(path)))
            return false;
        push(present, existing != null);
    }
    if (!ensure_parent(ASSET_ROOT) || !private_directory(ASSET_ROOT) ||
        !ensure_parent(BINDINGS) || !ensure_parent(SUBSCRIPTIONS))
        return false;

    let state = { version: 2, phase: "staged", active: running, mode: original_stat.mode,
        boot: boot_id(), present };
    return common.write_private_file(directory + "/previous", original) != null &&
        common.copy_private_file_atomic(candidate.config, directory + "/candidate") &&
        fs.mkdir(directory + "/assets", 0700) &&
        run([ "cp", "-R", candidate.asset_dir + "/.", directory + "/assets" ]) &&
        (!running || module_success("service/backup_artifacts.uc", [ "snapshot", directory + "/runtime", ...runtime_paths ])) &&
        common.write_private_json_file(directory + "/state.json", state) != null &&
        run([ "sync" ]) && fs.rename(directory, PENDING);
}

function remove_abandoned_directory(path) {
    let existing = fs.lstat(path);
    return !existing || (existing.type == "directory" && existing.uid == 0 && existing.mode == 0700 &&
        remove_directory(path));
}

function clean_abandoned_journals() {
    if (!remove_abandoned_directory(CONFIG_REPLACEMENT))
        return false;
    let existing = fs.lstat(STORE);
    if (!existing)
        return true;
    if (!private_directory(STORE) || !remove_abandoned_directory(FINISHED))
        return false;
    for (let path in fs.glob(STORE + "/.stage.*") || [])
        if (!remove_abandoned_directory(path))
            return false;
    return true;
}

function prepare_journal(candidate, original, original_stat, running, runtime_paths) {
    if (!ensure_parent(STORE) || !private_directory(STORE) || fs.lstat(PENDING) || !clean_abandoned_journals())
        return false;
    let directory = new_directory(STORE + "/.stage.XXXXXX");
    if (!directory)
        return false;

    try {
        if (build_journal(directory, candidate, original, original_stat, running, runtime_paths))
            return run([ "sync" ]);
    }
    catch (e) {}
    remove_directory(directory);
    return false;
}

function publish_directory(path) {
    return !fs.lstat(path) || fs.rename(path, displaced(path));
}

function publish_cache(path) {
    let previous = displaced(path);
    return fs.mkdir(path, 0700) && (!fs.lstat(previous) || run([ "cp", "-R", "-p", previous + "/.", path ]));
}

function publish_candidate(candidate) {
    for (let path in DIRECTORIES)
        if (!publish_directory(path))
            return false;

    if (!fs.rename(PENDING + "/assets", ASSETS) || !publish_cache(BINDINGS) || !publish_cache(SUBSCRIPTIONS))
        return false;

    for (let file in fs.glob(BINDINGS + "/*.filter-bindings"))
        if (!fs.unlink(file))
            return false;

    for (let file in fs.lsdir(candidate.binding_dir) || [])
        if (!common.copy_private_file_atomic(candidate.binding_dir + "/" + file, BINDINGS + "/" + file))
            return false;

    return run([ "sync" ]);
}

function restore_directories(state) {
    for (let index = 0; index < length(DIRECTORIES); index++) {
        let path = DIRECTORIES[index];
        let previous = displaced(path);
        if (path == SUBSCRIPTIONS && state.boot != boot_id())
            continue;
        if (fs.lstat(previous)) {
            if (!remove_directory(path) || !fs.rename(previous, path))
                return false;
        }
        else if (state.present[index] ? fs.lstat(path)?.type != "directory" : !remove_directory(path))
            return false;
    }

    return run([ "sync" ]);
}

function cleanup(state) {
    if (!clean_abandoned_journals())
        return false;
    for (let path in DIRECTORIES)
        if (path != SUBSCRIPTIONS || state.boot == boot_id())
            if (!remove_directory(displaced(path)))
                return false;
    // Keep a readable marker until the entire pending journal can be detached.
    return fs.rename(PENDING, FINISHED) && remove_directory(FINISHED);
}

function set_phase(state, phase) {
    let next = PENDING + "/state.next";
    state.phase = phase;
    return common.write_private_json_file(next, state) != null && fs.rename(next, STATE) &&
        run([ "sync" ]);
}

function has_uci_delta() {
    return (fs.stat(SAVE_DIR + "/forkop")?.size || 0) > 0;
}

function config_operation_failure(status, reason) {
    return failed(status == 3 ? "configuration_changed" : reason, "recovery_required");
}

function config_can_replace(descriptor) {
    // libuci locks the old inode and prepares a .forkop.uci-* file. It closes
    // that lock before renaming the temporary, so also check for the temporary
    // and confirm the locked inode is still the inode named by the config path.
    if (has_uci_delta() || length(fs.glob(CONFIG_DIR + "/.forkop.uci-*") || []))
        return false;
    let locked = fs.stat(descriptor);
    let current = fs.lstat(CONFIG);
    return locked && current?.type == "file" && locked.inode == current.inode &&
        locked.dev.major == current.dev.major && locked.dev.minor == current.dev.minor;
}

function replace_config(source, mode, state, publishing, descriptor, expected) {
    if (!remove_abandoned_directory(CONFIG_REPLACEMENT) || !fs.mkdir(CONFIG_REPLACEMENT, 0700))
        return 1;
    let status = 1;
    try {
        let stage = CONFIG_REPLACEMENT + "/forkop";
        if (common.copy_private_file_atomic(source, stage) && fs.chmod(stage, mode) &&
            (!publishing || set_phase(state, "publishing"))) {
            if (!config_can_replace(descriptor) || fs.readfile(descriptor) != expected)
                status = !publishing || set_phase(state, "staged") ? 3 : 1;
            else
                status = fs.rename(stage, CONFIG) && run([ "sync" ]) ? 0 : 1;
        }
    }
    catch (e) {}
    remove_abandoned_directory(CONFIG_REPLACEMENT);
    return status;
}

function locked_configuration(file, operation) {
    let state = read_state();
    let previous = fs.readfile(PREVIOUS);
    let live = file.read("all");
    if (!state || previous == null || live == null)
        return 1;
    let descriptor = "/proc/self/fd/" + file.fileno();
    if (!config_can_replace(descriptor))
        return 3;

    if (operation == "publish") {
        if (state.phase != "staged")
            return 1;
        if (live != previous)
            return 3;
        return replace_config(CANDIDATE, 0600, state, true, descriptor, live);
    }

    // Older preview journals did not record the published candidate. They
    // can safely recover only once the previous UCI bytes are in place.
    let fingerprint = uci_core.committed_config_fingerprint(descriptor);
    let candidate_matches = state.version == 2 && fingerprint != null &&
        fingerprint == uci_core.committed_config_fingerprint(CANDIDATE);
    if (operation == "restore") {
        if (live == previous && fs.lstat(CONFIG)?.mode == state.mode)
            return 0;
        if (live != previous && !candidate_matches)
            return 3;
        return replace_config(PREVIOUS, state.mode, state, false, descriptor, live);
    }

    let previous_matches = fingerprint != null && fingerprint == uci_core.committed_config_fingerprint(PREVIOUS);
    if ((operation == "finish-import" ? !candidate_matches : !previous_matches) ||
        !config_can_replace(descriptor) || fs.readfile(descriptor) != live)
        return 3;
    return set_phase(state, "done") ? 0 : 1;
}

function config_operation(operation) {
    let file = fs.open(CONFIG, "r");
    if (!file)
        return 1;
    let status = 1;
    try { status = file.lock("xn") ? locked_configuration(file, operation) : 3; }
    catch (e) {}
    file.close();
    return status;
}

function apply(rollback) {
    return module_success("service/lifecycle.uc", [ "backup-apply", OWNER,
        rollback ? "rollback" : "apply", rollback ? PREVIOUS : CANDIDATE ]);
}

function recover(before_start) {
    if (!fs.lstat(PENDING))
        return clean_abandoned_journals() ? result("idle") : failed("cleanup_failed", "recovery_required");
    let state = read_state();
    if (!state)
        return failed("recovery_journal_invalid", "recovery_required");
    if (state.phase == "done")
        return cleanup(state) ? result("recovered") : failed("cleanup_failed", "recovery_required");
    if (state.phase == "staged") {
        if (!restore_directories(state) || !set_phase(state, "done") || !cleanup(state))
            return failed("rollback_failed", "recovery_required");
        return result("recovered");
    }

    let status = config_operation("restore");
    if (status != 0)
        return config_operation_failure(status, "rollback_failed");
    let have_runtime = state.version == 2 && state.active;
    if (have_runtime && state.boot == boot_id() &&
        !module_success("service/lifecycle.uc", [ "backup-recover-reload", OWNER ]))
        return failed("rollback_failed", "recovery_required");
    if (!restore_directories(state) ||
        (have_runtime && !module_success("service/backup_artifacts.uc", [ "restore-lists", RUNTIME ])) ||
        (!before_start && state.active && !apply(true)) ||
        (have_runtime && !module_success("service/backup_artifacts.uc", [ "restore-destination", RUNTIME ])))
        return failed("rollback_failed", "recovery_required");
    status = config_operation("finish-rollback");
    if (status != 0)
        return config_operation_failure(status, "rollback_failed");
    if (!cleanup(state))
        return failed("cleanup_failed", "recovery_required");
    return result("recovered");
}

function import_file(path, work) {
    if (fs.lstat(PENDING))
        return failed("pending_import", "recovery_required");
    if (has_uci_delta())
        return failed("uncommitted_configuration");

    let original_stat = fs.lstat(CONFIG);
    let original = original_stat?.type == "file" ? fs.readfile(CONFIG) : null;
    if (original == null)
        return failed("configuration_unavailable");
    let candidate = prepare_file(path, work);
    if (!candidate.ok)
        return candidate;

    let pid = health.service_pid(xrust.SERVICE_NAME);
    if (pid == null)
        return failed("service_state_unavailable");
    if (module_success("service/state.uc", [ "sing-box-process-conflict" ]))
        return failed("runtime_ownership_conflict");
    let cursor = require("uci").cursor(work, work + "/uci-save", "");
    if (!cursor.load("forkop") || !cursor.set("forkop", "settings", "shutdown_correctly", pid > 0 ? "0" : "1") ||
        !cursor.commit("forkop") || !fs.chmod(candidate.config, 0600))
        return failed("staging_failed");
    let runtime_paths = [];
    if (pid > 0) {
        let previous_dir = work + "/previous-config";
        if (!fs.mkdir(previous_dir, 0700) || common.write_private_file(previous_dir + "/forkop", original) == null)
            return failed("staging_failed");
        let original_cursor = require("uci").cursor(previous_dir, work + "/uci-save", "");
        if (!original_cursor.load("forkop"))
            return failed("configuration_unavailable");
        runtime_paths = [ original_cursor.get("forkop", "settings", "config_path") || xrust.CONFIG_PATH,
            cursor.get("forkop", "settings", "config_path") || xrust.CONFIG_PATH ];
    }
    if (!prepare_journal(candidate, original, original_stat, pid > 0, runtime_paths))
        return failed("journal_unavailable", fs.lstat(PENDING) ? "recovery_required" : "rejected");

    let state = read_state();
    if (!state)
        return failed("recovery_journal_invalid", "recovery_required");
    let status = 1;
    let applied = false;
    try {
        status = upgrade_active() ? 3 : publish_candidate(candidate) ? config_operation("publish") : 1;
        applied = status == 0 && (!state.active || apply(false));
        if (applied) {
            status = config_operation("finish-import");
            if (status == 0)
                return cleanup(state) ? summary(state.active ? "applied" : "saved", candidate) :
                    failed("cleanup_failed", "recovery_required");
        }
    }
    catch (e) {}

    if (applied && read_state()?.phase == "done")
        return failed("journal_finalization_failed", "recovery_required");

    let restored = recover(false);
    return restored.ok ? (status == 3 && !applied ? failed("configuration_changed") :
        failed("apply_failed", "rolled_back")) : restored;
}

function main() {
    if (capture("id -u 2>/dev/null") != "0")
        return failed("administrator_required");
    let mode = ARGV[0];
    if (mode == "recover") {
        if (ARGV[1] == "--runtime-lock-held" && ARGV[3] == "--before-start")
            return lock_owned(RELOAD_LOCK, ARGV[2]) ? recover(true) : failed("forkop_busy");
        return with_locks(() => recover(false));
    }
    if (index([ "export", "inspect", "import" ], mode) < 0 || !ARGV[1])
        return failed("file_required");

    let work = new_directory("/tmp/forkop-config-backup.XXXXXX");
    if (!work)
        return failed("staging_failed");
    let outcome;
    try {
        if (mode == "inspect") {
            let candidate = prepare_file(ARGV[1], work);
            outcome = candidate.ok ? summary("valid", candidate) : candidate;
        }
        else
            outcome = with_locks(() => mode == "import" ? import_file(ARGV[1], work) : export_file(ARGV[1], work));
    }
    catch (e) {
        outcome = unexpected_failure();
    }
    remove_directory(work);
    return outcome;
}

let outcome;
try {
    outcome = main();
}
catch (e) {
    outcome = unexpected_failure();
}
common.write_json(outcome);
exit(outcome.ok ? 0 : 1);
