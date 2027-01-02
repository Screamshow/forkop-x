#!/usr/bin/env ucode

let fs = require("fs");
let constants = require("core.constants");
let xrust = require("xrust.binary");
let bytecode = require("core.bytecode");
let uci_core = require("core.uci");
let process_identity = require("core.process_identity");
let process_memory = require("core.process_memory");

function as_string(value) {
    return value == null ? "" : "" + value;
}

function env(name, fallback) {
    let value = getenv(name);
    return value == null ? as_string(fallback) : as_string(value);
}

const LIB_DIR = env("FORKOP_LIB", "/usr/lib/forkop");
const CONFIG_NAME = env("FORKOP_CONFIG_NAME", "forkop");
const CONFIG_PATH = env("FORKOP_CONFIG_PATH", "/etc/config/forkop");
const DEFAULT_CONFIG_PATH = env("FORKOP_DEFAULT_CONFIG_PATH", "/usr/share/forkop/defaults/forkop");
const RT_TABLES_PATH = env("FORKOP_RT_TABLES", "/etc/iproute2/rt_tables");
const BIN_PATH = env("FORKOP_BIN", "/usr/bin/forkop");
const INIT_PATH = env("FORKOP_INIT", "/etc/init.d/forkop");
const STEERING_HELPER = "/usr/share/forkop/steering";
const UI_UC = env("FORKOP_UI_UC", LIB_DIR + "/service/ui.uc");
const PACKAGE_UPGRADE_STATE = env("FORKOP_PACKAGE_UPGRADE_STATE", "/tmp/forkop-package-was-running");
const UPGRADE_RECOVERY_HOOK = "/etc/rc.d/S98forkop-upgrade-recovery";
const PACKAGE_UPGRADE_QUIESCE_FILE = env("FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE", "/var/run/forkop/package-upgrade.quiesce");
const UPGRADE_SING_BOX_WAIT_SECONDS = int(env("FORKOP_UPGRADE_SING_BOX_WAIT_SECONDS", "15"));
const UPGRADE_RESTORE_WAIT_SECONDS = int(env("FORKOP_UPGRADE_RESTORE_WAIT_SECONDS", "180"));
const COMPONENT_UPDATE_CHECK_CACHE_DIR = env("FORKOP_COMPONENT_UPDATE_CHECK_CACHE_DIR", "/var/run/forkop/component-update-checks");
const COMPONENT_UPDATE_CHECK_STATE_FILE = env("FORKOP_COMPONENT_UPDATE_CHECK_STATE_FILE", "/var/run/forkop/component-update-check.timestamp");
const PACKAGE_TEST_MODE = env("FORKOP_PACKAGE_TEST_MODE", "") != "";
const LEGACY_TORRSERVER_SERVICE = "forkop-torrserver-direct";
const LEGACY_TORRSERVER_TABLE = "ForkopTorrServerDirect";
const PACKAGE_TEST_ROOT = PACKAGE_TEST_MODE ? env("FORKOP_PACKAGE_TEST_ROOT", "") : "";
const LEGACY_TORRSERVER_RULESET = PACKAGE_TEST_ROOT + "/tmp/forkop-torrserver-direct.nft";
const LEGACY_TORRSERVER_LINKS = PACKAGE_TEST_ROOT + "/tmp/forkop-legacy-torrserver-links";
const LEGACY_TORRSERVER_ROLLBACK_LINKS = LEGACY_TORRSERVER_LINKS + ".rollback";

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

function command_success_from_args(args) {
    return normalize_status(system(command_from_args(args) + " >/dev/null 2>&1")) == 0;
}

function path_exists(path) {
    return fs.stat(as_string(path)) != null;
}

function sing_box_exe_path(path) {
    return xrust.exe_kind(path) != "other" || xrust.is_legacy_exe(path);
}

function sing_box_process_count() {
    let count = 0;
    for (let exe_path in fs.glob("/proc/[0-9]*/exe")) {
        if (sing_box_exe_path(fs.readlink(exe_path)) &&
            xrust.is_proxy_cmdline(fs.readfile(substr(exe_path, 0, -3) + "cmdline")))
            count++;
    }
    return count;
}

function wait_for_upgrade_sing_box_exit() {
    let timeout = UPGRADE_SING_BOX_WAIT_SECONDS;

    // Package removal stops the old service asynchronously. This is especially
    // visible when upgrading from 1.3.16 and from legacy releases up to 1.2.7:
    // postinst can otherwise reach the guarded start while the old child is
    // still present. Wait for it to exit, but never kill a process by name.
    while (sing_box_process_count() > 0) {
        if (timeout <= 0)
            return false;
        command_success_from_args([ "sleep", "1" ]);
        timeout--;
    }

    return true;
}

function unlink_if_exists(path) {
    if (path_exists(path))
        fs.unlink(as_string(path));
}

function clear_component_update_check_cache() {
    for (let path in fs.glob(COMPONENT_UPDATE_CHECK_CACHE_DIR + "/*"))
        unlink_if_exists(path);
    unlink_if_exists(COMPONENT_UPDATE_CHECK_STATE_FILE);
}

function remove_rt_tables_entry() {
    let data = fs.readfile(RT_TABLES_PATH);
    if (data == null)
        return true;

    let changed = false;
    let lines = [];
    for (let line in split(data, "\n")) {
        if (match(line, /^\s*105\s+forkop\s*$/) != null ||
            match(line, /^\s*[0-9]+\s+forkop\s+# forkop-x-tproxy\s*$/) != null) {
            changed = true;
            continue;
        }
        push(lines, line);
    }

    return !changed || fs.writefile(RT_TABLES_PATH, join("\n", lines)) != null;
}

function ascii_lower(value) {
    let upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let lower = "abcdefghijklmnopqrstuvwxyz";
    return replace(as_string(value), /[A-Z]/g, function(ch) {
        return substr(lower, index(upper, ch), 1);
    });
}

function truthy(value) {
    value = ascii_lower(trim(as_string(value)));
    return value == "1" || value == "true" || value == "yes" || value == "on";
}

function dont_touch_dhcp_enabled() {
    return truthy(uci_core.get(CONFIG_NAME + ".settings.dont_touch_dhcp"));
}

function restore_dnsmasq_if_needed() {
    if (dont_touch_dhcp_enabled())
        return;

    // The backend owns the transaction marker and decides whether rollback is
    // safe. Do not invoke a second raw failsafe pass after it returns.
    command_success_from_args([ BIN_PATH, "restore_dnsmasq" ]);
}

function remember_upgrade_state(action) {
    // opkg invokes prerm without an action argument on some supported
    // OpenWrt 24 builds, including a normal version upgrade.  The old
    // action-based branch then erased the only hand-off telling postinst to
    // restore a service that was deliberately stopped for the package swap.
    // Service state is the authoritative input here: a marker is written only
    // when Forkop was actually running immediately before prerm.
    if (command_success_from_args([ INIT_PATH, "status" ]))
        fs.writefile(PACKAGE_UPGRADE_STATE, "1\n");
    else
        unlink_if_exists(PACKAGE_UPGRADE_STATE);
}

function current_pid() {
    let stat = as_string(fs.readfile("/proc/self/stat"));
    let separator = index(stat, " ");
    return separator > 0 ? substr(stat, 0, separator) : "";
}

function parent_pid() {
    let stat = as_string(fs.readfile("/proc/self/stat"));
    let marker = rindex(stat, ") ");
    if (marker < 0)
        return "";
    let fields = split(substr(stat, marker + 2), " ");
    return length(fields) > 1 && match(as_string(fields[1]), /^[0-9]+$/) != null ? fields[1] : "";
}

function process_parent_pid(pid) {
    for (let line in split(as_string(fs.readfile("/proc/" + pid + "/status")), "\n")) {
        if (index(line, "PPid:") == 0) {
            let parent = trim(substr(line, 5));
            return match(parent, /^[0-9]+$/) != null ? parent : "";
        }
    }
    return "";
}

function package_transaction_pid() {
    let pid = current_pid();
    for (let i = 0; i < 12 && pid != "" && pid != "1"; i++) {
        let comm = trim(as_string(fs.readfile("/proc/" + pid + "/comm")));
        if (comm == "apk" || comm == "opkg" || comm == "opkg-cl")
            return pid;
        pid = process_parent_pid(pid);
    }
    return parent_pid();
}

function begin_upgrade_quiesce(action) {
    // opkg on supported OpenWrt 24 builds can omit the prerm action during an
    // upgrade.  Treat every non-removal package replacement as an upgrade and
    // pin the marker to the apk/opkg ancestor, which remains alive until
    // postinst has completed. The immediate parent is only the Forkop command
    // wrapper and exits with prerm.
    if (as_string(action) == "remove")
        return true;
    let pid = package_transaction_pid();
    if (pid == "")
        pid = current_pid();
    return pid != "" && command_success_from_args([ "ucode", "-L", LIB_DIR, UI_UC, "transfer-package-upgrade-quiesce", pid ]);
}

function clear_upgrade_quiesce() {
    unlink_if_exists(PACKAGE_UPGRADE_QUIESCE_FILE);
}

function wait_for_restored_service() {
    let timeout = UPGRADE_RESTORE_WAIT_SECONDS;

    // start_service() deliberately detaches when invoked from a procd package
    // transaction.  Do not let postinst return while that worker is still
    // starting: the component updater would otherwise mistake the transient
    // state for failure and launch a concurrent restart.
    while (timeout >= 0) {
        if (path_exists(UI_UC) && command_success_from_args([ "ucode", "-L", LIB_DIR, UI_UC, "service-action-idle" ])) {
            if (command_success_from_args([ INIT_PATH, "status" ]))
                return true;
        }
        if (timeout <= 0)
            break;
        command_success_from_args([ "sleep", "1" ]);
        timeout--;
    }

    return false;
}

function wait_for_existing_service_action() {
    let remaining = UPGRADE_RESTORE_WAIT_SECONDS;
    while (remaining >= 0) {
        if (path_exists(UI_UC) && command_success_from_args([ "ucode", "-L", LIB_DIR, UI_UC, "service-action-idle" ]))
            return true;
        if (remaining == 0)
            break;
        command_success_from_args([ "sleep", "1" ]);
        remaining--;
    }
    return false;
}

function legacy_torrserver_link_owned(target) {
    return target == "../init.d/" + LEGACY_TORRSERVER_SERVICE ||
        target == "/etc/init.d/" + LEGACY_TORRSERVER_SERVICE;
}

function restore_legacy_torrserver_links(snapshot) {
    let contents = fs.readfile(snapshot);
    if (contents == null)
        return false;
    for (let line in split(contents, "\n")) {
        let entry = match(line, /^(S100|K9) (.+)$/);
        if (!entry || !legacy_torrserver_link_owned(entry[2]))
            continue;
        let link = PACKAGE_TEST_ROOT + "/etc/rc.d/" + entry[1] + LEGACY_TORRSERVER_SERVICE;
        if (fs.lstat(link) == null && !command_success_from_args([ "ln", "-s", entry[2], link ])) {
            warn("Could not restore a legacy TorrServer Direct boot link for rollback.\n");
            return false;
        }
    }
    return true;
}

function prerm_cleanup(action) {
    if (env("IPKG_INSTROOT", "") != "")
        return true;

    if (!begin_upgrade_quiesce(action)) {
        warn("Unable to acquire Forkop package upgrade quiesce state.\n");
        return false;
    }
    if (as_string(action) != "remove" && !wait_for_existing_service_action()) {
        warn("Timed out waiting for a Forkop service action before package upgrade.\n");
        unlink_if_exists(PACKAGE_UPGRADE_STATE);
        clear_upgrade_quiesce();
        return false;
    }
    // Keep the running profile intact if the upgrade cannot take ownership.
    // Check rollback before stopping services or replacing the helper.
    let steering_state = "/var/run/forkop-steering.state";
    if (!PACKAGE_TEST_MODE && path_exists(steering_state) &&
        path_exists(STEERING_HELPER) && !command_success_from_args([ STEERING_HELPER, "restore" ]) &&
        path_exists(steering_state)) {
        warn("Cannot restore the original NAPI affinity before package replacement.\n");
        if (as_string(action) != "remove")
            clear_upgrade_quiesce();
        return false;
    }
    remember_upgrade_state(action);
    // The files under /usr/lib/forkop are replaced right after this returns.
    // Dropping the cache's short-lived validation stamp makes the next process
    // re-check the manifest against the new sources instead of trusting a
    // library compiled from the old ones.
    bytecode.invalidate_validation_stamp();
    if (!PACKAGE_TEST_MODE) {
        if (!constants.FORKOP_LITE && path_exists('/etc/init.d/forkop-tailscale'))
            command_success_from_args([ '/etc/init.d/forkop-tailscale', 'stop' ]);
        if (!constants.FORKOP_LITE && path_exists('/etc/init.d/forkop-support') &&
            !command_success_from_args([ "ucode", LIB_DIR + "/support/keep-session.uc",
                as_string(action), package_transaction_pid() ]))
            command_success_from_args([ '/etc/init.d/forkop-support', 'stop' ]);
        if (!command_success_from_args([ "env", "FORKOP_INTERNAL_SERVICE_STOP=1", INIT_PATH, "stop" ])) {
            warn("Unable to stop Forkop before package replacement.\n");
            return false;
        }
        if (path_exists(STEERING_HELPER) && !command_success_from_args([ STEERING_HELPER, "restore" ]) &&
            path_exists(steering_state)) {
            warn("Could not restore the previous NAPI affinity before package removal. Check Packet Steering.\n");
            clear_upgrade_quiesce();
            return false;
        }
        restore_dnsmasq_if_needed();
    }
    if (!remove_rt_tables_entry()) {
        warn("Unable to remove Forkop routing table entry before package replacement.\n");
        return false;
    }
    // opkg --force-reinstall runs prerm remove during a downgrade. Keep
    // recovery armed until the rollback owner verifies the complete set.
    if (as_string(action) == "remove" && env("FORKOP_OPKG_ROLLBACK", "") != "1" &&
        path_exists(UPGRADE_RECOVERY_HOOK) &&
        !command_success_from_args([ UPGRADE_RECOVERY_HOOK, "commit" ])) {
        warn("Unable to cancel Forkop package recovery before removal.\n");
        return false;
    }
    if ((!PACKAGE_TEST_MODE || PACKAGE_TEST_ROOT != "") && fs.lstat(LEGACY_TORRSERVER_ROLLBACK_LINKS) != null) {
        if (as_string(action) != "remove" && !restore_legacy_torrserver_links(LEGACY_TORRSERVER_ROLLBACK_LINKS))
            return false;
        unlink_if_exists(LEGACY_TORRSERVER_ROLLBACK_LINKS);
    }
    return true;
}

function queue_zapret_manager_migration() {
    // Start only after Forkop recovery succeeded. The worker waits for the
    // parent component action to release its lock before touching the panel.
    if (!PACKAGE_TEST_MODE && !constants.FORKOP_LITE)
        command_success_from_args([ "sh", "/usr/share/forkop/zapret-manager-upgrade.sh", "queue" ]);
}

function clean_lite_yacd() {
    if (PACKAGE_TEST_MODE || !constants.FORKOP_LITE)
        return;
    let workdir = uci_core.get(CONFIG_NAME + ".settings.xrust_workdir") || "/usr/share/xrust";
    if (replace(workdir, /\/+$/, "") != "/usr/share/xrust")
        return;
    command_success_from_args([ "sh", LIB_DIR + "/service/yacd-cleanup.sh",
        "/usr/share/xrust/ui", LIB_DIR + "/service/yacd-stock.sha256" ]);
}

function legacy_torrserver_batch_running() {
    if (!path_exists(LEGACY_TORRSERVER_RULESET))
        return false;
    let shell_command = command_from_args([ "nft", "-f", LEGACY_TORRSERVER_RULESET ]) + " >/dev/null 2>&1";
    for (let path in fs.glob("/proc/[0-9]*/cmdline") || []) {
        let args = split(fs.readfile(path) || "", "\x00");
        let binary = replace(args[0] || "", /^.*\//, "");
        if ((binary == "nft" && args[1] == "-f" && args[2] == LEGACY_TORRSERVER_RULESET) ||
            (binary == "sh" && args[1] == "-c" && args[2] == shell_command))
            return true;
    }
    return false;
}

function stop_legacy_torrserver_worker() {
    let services = process_memory.ubus_services(LEGACY_TORRSERVER_SERVICE);
    if (type(services) != "object")
        return false;
    let legacy = services[LEGACY_TORRSERVER_SERVICE];
    let workers = {};
    if (legacy != null) {
        for (let instance in values(legacy.instances || {})) {
            let pid = int(instance.pid || 0);
            let ticks = process_identity.start_ticks(pid);
            if (ticks != null)
                workers[pid] = ticks;
        }
        // The old init script may already have been replaced.
        command_success_from_args([ "ubus", "call", "service", "delete",
            sprintf("%J", { name: LEGACY_TORRSERVER_SERVICE }) ]);
        services = process_memory.ubus_services(LEGACY_TORRSERVER_SERVICE);
    }

    // On older procd builds the last nft subprocess can outlive its worker.
    // Confirm both have stopped before removing the table they can recreate.
    for (let remaining = 6; remaining >= 0; remaining--) {
        if (type(services) != "object")
            return false;
        if (services[LEGACY_TORRSERVER_SERVICE] == null) {
            let running = false;
            for (let pid in keys(workers))
                if (process_identity.start_ticks(pid) == workers[pid])
                    running = true;
            if (!running && !legacy_torrserver_batch_running())
                return true;
        }
        if (remaining > 0) {
            sleep(1000);
            services = process_memory.ubus_services(LEGACY_TORRSERVER_SERVICE);
        }
    }
    return false;
}

function legacy_torrserver_table_present() {
    let pipe = fs.popen("nft list tables 2>/dev/null", "r");
    if (!pipe)
        return null;
    let tables = pipe.read("all");
    if (pipe.close() != 0)
        return null;
    return index(split(tables || "", "\n"), "table inet " + LEGACY_TORRSERVER_TABLE) >= 0;
}

function finish_legacy_torrserver_links(restore) {
    if (restore) {
        let has_rollback = fs.lstat(LEGACY_TORRSERVER_ROLLBACK_LINKS) != null;
        let snapshot = has_rollback ? LEGACY_TORRSERVER_ROLLBACK_LINKS : LEGACY_TORRSERVER_LINKS;
        let has_snapshot = fs.lstat(snapshot) != null;
        if (has_snapshot && !restore_legacy_torrserver_links(snapshot))
            return;
        if (!has_rollback && !path_exists("/lib/apk/db/installed")) {
            let retained = has_snapshot ? fs.rename(snapshot, LEGACY_TORRSERVER_ROLLBACK_LINKS) :
                fs.writefile(LEGACY_TORRSERVER_ROLLBACK_LINKS, "") != null;
            if (!retained)
                warn("Could not retain the legacy TorrServer Direct boot links for opkg rollback.\n");
            return;
        }
    }
    else {
        unlink_if_exists(LEGACY_TORRSERVER_ROLLBACK_LINKS);
    }
    unlink_if_exists(LEGACY_TORRSERVER_LINKS);
}

function retire_torrserver_direct(rc_dir) {
    if (!stop_legacy_torrserver_worker())
        return false;

    if (fs.lstat(LEGACY_TORRSERVER_RULESET) != null && !fs.unlink(LEGACY_TORRSERVER_RULESET))
        return false;
    let table = legacy_torrserver_table_present();
    if (table === null || (table && !command_success_from_args([ "nft", "delete", "table", "inet", LEGACY_TORRSERVER_TABLE ]) &&
        legacy_torrserver_table_present() !== false))
        return false;

    // Keep the old boot links available for rollback until live cleanup completes.
    let links_removed = true;
    for (let prefix in [ "S100", "K9" ]) {
        let link = rc_dir + "/" + prefix + LEGACY_TORRSERVER_SERVICE;
        let target = fs.readlink(link);
        if (legacy_torrserver_link_owned(target) && !fs.unlink(link))
            links_removed = false;
    }
    return links_removed;
}

function legacy_luci_opkg_rollback() {
    let prefix = PACKAGE_TEST_ROOT + "/tmp/";
    if (index(INIT_PATH, prefix) != 0)
        return false;
    let adapter = match(substr(INIT_PATH, length(prefix)), /^(forkop-updates\.[a-zA-Z0-9]+)\/package-init$/);
    if (adapter == null)
        return false;

    let proc = "/proc/" + package_transaction_pid();
    let manager = trim(as_string(fs.readfile(proc + "/comm")));
    if (manager != "opkg" && manager != "opkg-cl")
        return false;
    let args = split(as_string(fs.readfile(proc + "/cmdline")), "\x00");
    if (index(args, "install") < 0 || index(args, "--force-reinstall") < 0)
        return false;

    // The old updater also uses this adapter for forward installs, including
    // a forced Xrust install. Only its saved rollback archives identify undo.
    let plan = fs.readfile(prefix + adapter[1] + "/recovery-packages.tsv");
    for (let line in split(as_string(plan), "\n")) {
        let row = split(line, "\t");
        if (length(row) == 3 && row[2] != "" && index(args, row[2]) >= 0)
            return true;
    }
    return false;
}

function postinst_restore(defer_retirement) {
    if (env("IPKG_INSTROOT", "") != "")
        return true;

    clear_component_update_check_cache();
    bytecode.invalidate_validation_stamp();
    if (!PACKAGE_TEST_MODE && !constants.FORKOP_LITE && path_exists('/etc/forkop-tailscale/enabled') && path_exists('/etc/init.d/forkop-tailscale'))
        command_success_from_args([ '/etc/init.d/forkop-tailscale', 'start' ]);
    let config = fs.readfile(CONFIG_PATH);
    if (config == null || trim(as_string(config)) == "") {
        let defaults = fs.readfile(DEFAULT_CONFIG_PATH);
        if (defaults == null || trim(as_string(defaults)) == "") {
            warn("Unable to restore missing Forkop configuration: packaged defaults are unavailable.\n");
            return false;
        }
        if (fs.writefile(CONFIG_PATH, defaults) == null ||
            !command_success_from_args([ "chmod", "0644", CONFIG_PATH ])) {
            warn("Unable to restore missing Forkop configuration.\n");
            return false;
        }
    }

    if (!uci_core.load(CONFIG_NAME) || !uci_core.exists(CONFIG_NAME + ".settings")) {
        warn("Forkop configuration is invalid or unavailable to UCI.\n");
        return false;
    }

    let retirement_ok = (PACKAGE_TEST_MODE && PACKAGE_TEST_ROOT == "") ||
        defer_retirement ||
        retire_torrserver_direct(PACKAGE_TEST_ROOT + "/etc/rc.d");
    if (!retirement_ok)
        warn("Could not completely remove the legacy TorrServer Direct helper state.\n");

    if (path_exists(PACKAGE_UPGRADE_STATE)) {
        if (!wait_for_upgrade_sing_box_exit()) {
            warn("Timed out waiting for the previous Forkop Xrust runtime to exit; startup was not attempted.\n");
            return false;
        }

        if (!command_success_from_args([ INIT_PATH, "start" ])) {
            warn("Forkop package restore could not start the service.\n");
            return false;
        }
        if (!wait_for_restored_service()) {
            warn("Timed out waiting for the Forkop package restore to finish.\n");
            return false;
        }
        unlink_if_exists(PACKAGE_UPGRADE_STATE);
    }
    clear_upgrade_quiesce();

    if (!retirement_ok)
        return false;
    if (!defer_retirement) {
        clean_lite_yacd();
        queue_zapret_manager_migration();
    }
    return true;
}

function luci_cache_globs() {
    let configured = env("FORKOP_LUCI_CACHE_GLOBS", "");
    if (configured != "")
        return split(configured, /[ \t\r\n]+/);

    return [ "/var/luci-indexcache*", "/tmp/luci-indexcache*" ];
}

function remove_luci_index_cache() {
    for (let pattern in luci_cache_globs()) {
        pattern = as_string(pattern);
        if (pattern == "")
            continue;

        for (let path in fs.glob(pattern))
            unlink_if_exists(path);
    }
}

function luci_postinst() {
    remove_luci_index_cache();
    if (!PACKAGE_TEST_MODE) {
        if (path_exists("/etc/init.d/rpcd"))
            command_success_from_args([ "/etc/init.d/rpcd", "reload" ]);
        command_success_from_args([ "logger", "-t", "forkop", "[info] Package defaults applied" ]);
    }
    return true;
}

let mode = ARGV[0] || "";

if (mode == "prerm")
    exit(prerm_cleanup(ARGV[1]) ? 0 : 1);
else if (mode == "postinst") {
    // opkg configures pending packages while restoring their LuCI companions.
    // Only that rollback may defer retirement until the backend is replaced.
    // Older saved recovery scripts identify themselves by their init adapter.
    let defer_retirement = fs.lstat(LEGACY_TORRSERVER_ROLLBACK_LINKS) != null &&
        (env("FORKOP_OPKG_ROLLBACK", "") == "1" ||
            INIT_PATH == PACKAGE_TEST_ROOT + "/etc/forkop/upgrade-recovery/package-init" ||
            legacy_luci_opkg_rollback());
    let restored = postinst_restore(defer_retirement);
    if (!defer_retirement && env("IPKG_INSTROOT", "") == "" && (!PACKAGE_TEST_MODE || PACKAGE_TEST_ROOT != ""))
        finish_legacy_torrserver_links(!restored);
    if (restored && !defer_retirement && env("IPKG_INSTROOT", "") == "" &&
        !PACKAGE_TEST_MODE && path_exists(STEERING_HELPER))
        command_success_from_args([ STEERING_HELPER, "apply" ]);
    exit(restored ? 0 : 1);
}
else if (mode == "remove-rt-tables-entry")
    exit(remove_rt_tables_entry() ? 0 : 1);
else if (mode == "retire-torrserver-direct")
    exit(retire_torrserver_direct(ARGV[1] || "/etc/rc.d") ? 0 : 1);
else if (mode == "luci-postinst")
    exit(luci_postinst() ? 0 : 1);
else if (mode == "sing-box-exe-path-fixture")
    exit(sing_box_exe_path(ARGV[1]) ? 0 : 1);
else {
    warn("Usage: service/package.uc <prerm|postinst|remove-rt-tables-entry|retire-torrserver-direct|luci-postinst>\n");
    exit(1);
}
