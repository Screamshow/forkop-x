#!/bin/sh
set -eu

repo="$(cd "$(dirname "$0")/.." && pwd)"
init_script="$repo/forkop/files/etc/init.d/forkop"
initd="$repo/forkop/files/usr/lib/service/initd.uc"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

initscript="$fixture/forkop"
ln -s "$init_script" "$initscript"
. "$init_script"

# Keep regular BadWAN callbacks on the operator's delay. Packet Steering
# needs its own delay so it runs after OpenWrt's stock callbacks.
procd_open_trigger() { :; }
procd_close_trigger() { :; }
procd_add_config_trigger() { printf 'config:%s:%s\n' "$PROCD_RELOAD_DELAY" "$*"; }
procd_add_interface_trigger() { printf 'interface:%s:%s\n' "$PROCD_RELOAD_DELAY" "$*"; }
procd_add_raw_trigger() { printf 'raw:%s\n' "$*"; }

if command -v ucode >/dev/null 2>&1; then
    {
        cat <<'UCODE'
const CONFIG_NAME = "forkop";
const SERVICE_INIT = "/etc/init.d/forkop";
const CONFIG_CHANGE_REASON = "on_config_change";
const STEERING_HELPER = "/usr/share/forkop/steering";
const SERVICE_NAME = "forkop";
const SERVICE_TRIGGER_SYNC_FILE = "";
let settings = {
    enable_badwan_interface_monitoring: "1",
    badwan_monitored_interfaces: "testwan",
    badwan_reload_delay: "5000"
};
function object_or_empty(value) { return value || {}; }
function option(value, key, fallback) { return value[key] || fallback; }
function uci_settings() { return settings; }
function initd_service_trigger_sync_requested(path) { }
function command_from_args(args) {
    assert(args[0] == "ubus" && args[1] == "call" &&
        args[2] == "service" && args[3] == "set");
    let payload = json(args[4]);
    let expected = [
        [ "config.change", [ "if", [ "eq", "package", "forkop" ],
            [ "run_script", SERVICE_INIT, "reload", "on_config_change" ] ], 5000 ],
        [ "interface.*.up", [ "if", [ "eq", "interface", "wan" ],
            [ "run_script", SERVICE_INIT, "handle_wan_up" ] ], 5000 ],
        [ "config.change", [ "if", [ "eq", "package", "network" ],
            [ "run_script", STEERING_HELPER, "event" ] ], 3000 ],
        [ "config.change", [ "if", [ "eq", "package", "firewall" ],
            [ "run_script", STEERING_HELPER, "event" ] ], 3000 ],
        [ "interface.*", [ [ "run_script", STEERING_HELPER, "event" ] ], 3000 ],
        [ "interface.*", [ "if", [ "eq", "interface", "lan" ],
            [ "run_script", SERVICE_INIT, "reload", "lan-api-address" ] ], 5000 ],
        [ "interface.*.up", [ "if", [ "eq", "interface", "testwan" ],
            [ "run_script", SERVICE_INIT, "handle_wan_up", "testwan" ] ], 5000 ]
    ];
    assert(payload.name == SERVICE_NAME && sprintf("%J", payload.triggers) == sprintf("%J", expected));
    return "";
}
function command_status(command) { return 0; }
UCODE
        sed -n '/^function trigger_rows(/,/^}/p; /^function trigger_plan(/,/^}/p; /^function sync_backup_service_triggers(/,/^}/p' "$initd"
        cat <<'UCODE'
assert(sync_backup_service_triggers() == 0);
trigger_plan(settings);
UCODE
    } > "$fixture/plan.uc"
    ucode "$fixture/plan.uc" > "$fixture/plan"

    {
        cat <<'UCODE'
const STEERING_HELPER = "/usr/share/forkop/steering";
const LIB_DIR = "/usr/lib/forkop";
const LIFECYCLE_UC = LIB_DIR + "/service/lifecycle.uc";
const BIN_PATH = "/usr/bin/forkop";
const SERVICE_NAME = "forkop";
const SERVICE_INIT = "/etc/init.d/forkop";
const RELOAD_LOCK_DIR = "runtime";
const START_RUNTIME_LOCK_WAIT_SECONDS = "30";
const START_FAILURE_FILE = "";
const START_RETRY_FILE = "";
const START_RETRY_PID_FILE = "";
const START_RETRY_DELAY_SECONDS = "";
const PENDING_RELOAD_FILE = "";
let calls = [], locked = false, result = 0;
function as_string(value) { return "" + value; }
function acquire_start_lock() { return locked = true; }
function acquire_runtime_dir_lock_wait(path, owner, wait) { return acquire_start_lock(); }
function release_runtime_dir_lock(path) { locked = false; }
function uci_settings() { return {}; }
function start_plan_value(reason, owner, settings, known) { return { bin_ok: true, job_id: "job" }; }
function file_exists(path) { return true; }
function file_executable(path) { return true; }
function module_status(path, args) { return result; }
function command_status_from_args(args) { return result; }
function command_success_from_args(args) {
    if (args[0] == STEERING_HELPER) {
        assert(locked);
        push(calls, args[1]);
        return false;
    }
    return true;
}
function restore_dnsmasq_failsafe() { }
function start_failure_blocks_retry(path) { return true; }
function reset_start_retry() { }
function mark_start_retry(path, reason) { }
function schedule_start_retry(path, delay) { }
function begin_external_service_action(action, source, owner) { return "job"; }
function finish_external_service_action(action, job_id, status) { }
function active_service_action_value() { return ""; }
function run_pending_reload_if_requested(path, init) { }
function drain_pending_reload() { }
function owner_pid_value() { return 1; }
UCODE
        sed -n '
            /^function update_packet_steering(/,/^}/p
            /^function start_service(/,/^}/p
            /^function main_service(/,/^}/p
            /^function restart_service(/,/^}/p
            /^function stop_finish(/,/^}/p
            /^function stop_service(/,/^}/p
        ' "$initd"
        cat <<'UCODE'
assert(start_service("fixture", 1) == 0);
assert(main_service() == 0);
assert(restart_service(1, false) == 0);
assert(stop_service(1) == 0);
assert(join(",", calls) == "apply,apply,apply,restore");
result = 2;
assert(start_service("fixture", 1) == 2);
assert(main_service() == 2);
assert(restart_service(1, false) == 2);
assert(stop_service(1) == 2);
assert(length(calls) == 4 && !locked);
UCODE
    } > "$fixture/lifecycle.uc"
    ucode "$fixture/lifecycle.uc" > /dev/null

    {
        cat <<'UCODE'
const STEERING_HELPER = "/usr/share/forkop/steering";
const STATE_UC = "state", UPDATES_UC = "updates", RULESET_CACHE_UC = "rulesets";
const RELOAD_LOCK_DIR = "runtime", BACKUP_PENDING_DIR = "backup";
const AUTOMATIC_LATENCY_PENDING_FILE = "latency";
const SB_SERVICE_MIXED_INBOUND_ADDRESS = "127.0.0.1", SB_SERVICE_MIXED_INBOUND_PORT = 4534;
let fs = { lstat: () => null, stat: () => null };
let calls = [], locked = false, result = 0, executable = true;
function log_message() { }
function owner_pid() { return 1; }
function remove_file() { }
function release_reload_lock() { locked = false; }
function module_success(path, args) {
    if (args[0] == "acquire-runtime-dir-lock")
        return locked = true;
    if (args[0] == "release-runtime-dir-lock") {
        assert(locked);
        release_reload_lock();
        return true;
    }
    return false;
}
function module_status_with_env() { return 0; }
function module_status() { return 0; }
function setting_bool() { return false; }
function as_string(value) { return "" + value; }
function restart() { assert(locked); push(calls, "restart"); return result; }
function command_success_from_args(args) {
    assert(locked);
    if (args[0] == "test") {
        assert(args[1] == "-x" && args[2] == STEERING_HELPER);
        return executable;
    }
    assert(args[0] == STEERING_HELPER && args[1] == "apply");
    push(calls, "apply");
    return false;
}
UCODE
        sed -n '/^function manual_restart(/,/^}/p' "$repo/forkop/files/usr/lib/service/lifecycle.uc"
        cat <<'UCODE'
assert(manual_restart() == 0 && !locked);
assert(join(",", calls) == "restart,apply");
result = 2;
assert(manual_restart() == 2 && !locked);
result = 0;
executable = false;
assert(manual_restart() == 0 && !locked);
assert(join(",", calls) == "restart,apply,restart,restart");
UCODE
    } > "$fixture/manual-restart.uc"
    ucode "$fixture/manual-restart.uc" > /dev/null

    package="$repo/forkop/files/usr/lib/service/package.uc"
    {
        cat <<'UCODE'
const STEERING_HELPER = "/usr/share/forkop/steering";
const INIT_PATH = "/etc/init.d/forkop";
const PACKAGE_UPGRADE_STATE = "";
const UPGRADE_RECOVERY_HOOK = "";
const PACKAGE_TEST_MODE = ARGV[1] == "test";
const PACKAGE_TEST_ROOT = "";
const LEGACY_TORRSERVER_ROLLBACK_LINKS = "";
const LIB_DIR = "";
let constants = { FORKOP_LITE: false };
let bytecode = { invalidate_validation_stamp: () => true };
let fs = { lstat: () => null };
function as_string(value) { return "" + value; }
function env(name, fallback) {
    return name == "IPKG_INSTROOT" && ARGV[1] == "image" ? "/fixture" : fallback;
}
function path_exists(path) {
    return path == STEERING_HELPER ||
        (path == "/var/run/forkop-steering.state" &&
            (ARGV[1] == "reject" || ARGV[1] == "quiesce" || ARGV[1] == "timeout"));
}
function command_success_from_args(args) {
    if (args[0] == "env" && args[2] == INIT_PATH && args[3] == "stop") {
        print("stop\n");
        return ARGV[1] != "fail";
    }
    if (args[0] == STEERING_HELPER) {
        print(args[1], "\n");
        return ARGV[1] != "reject";
    }
    return true;
}
function begin_upgrade_quiesce(action) { return ARGV[1] != "quiesce"; }
function wait_for_existing_service_action() { return ARGV[1] != "timeout"; }
function unlink_if_exists(path) { }
function clear_upgrade_quiesce() { }
function remember_upgrade_state(action) { }
function package_transaction_pid() { return 1; }
function restore_dnsmasq_if_needed() { }
function remove_rt_tables_entry() { return true; }
function restore_legacy_torrserver_links(path) { return true; }
function postinst_restore(defer_retirement) { return ARGV[1] != "fail"; }
function legacy_luci_opkg_rollback() { return false; }
function finish_legacy_torrserver_links(restore) { }
let mode = ARGV[0];
UCODE
        sed -n '/^function prerm_cleanup(/,/^}/p; /^if (mode == "prerm")$/,/^else if (mode == "remove-rt-tables-entry")$/{ /^else if (mode == "remove-rt-tables-entry")$/d; p; }' "$package"
    } > "$fixture/package.uc"
    [ "$(ucode "$fixture/package.uc" postinst normal)" = apply ] ||
        fail 'successful postinst did not request apply with Forkop stopped'
    [ -z "$(ucode "$fixture/package.uc" postinst image)" ] ||
        fail 'image installation requested live apply'
    [ -z "$(ucode "$fixture/package.uc" postinst test)" ] ||
        fail 'package test mode requested live apply'
    if observed="$(ucode "$fixture/package.uc" postinst fail 2>/dev/null)"; then
        fail 'failed postinst reported success'
    fi
    [ -z "$observed" ] || fail 'failed postinst requested live apply'
    [ "$(ucode "$fixture/package.uc" prerm upgrade)" = "$(printf 'stop\nrestore')" ] ||
        fail 'prerm did not request restore after stopping Forkop'
    if observed="$(ucode "$fixture/package.uc" prerm fail 2>/dev/null)"; then
        fail 'failed prerm stop reported success'
    fi
    [ "$observed" = stop ] || fail 'prerm requested restore after a failed stop'
    if observed="$(ucode "$fixture/package.uc" prerm reject 2>/dev/null)"; then
        fail 'prerm would remove a required recovery helper'
    fi
    [ "$observed" = restore ] || fail 'failed restore stopped the service'
    for failure in quiesce timeout; do
        if observed="$(ucode "$fixture/package.uc" prerm "$failure" 2>/dev/null)"; then
            fail "prerm reported success after $failure"
        fi
        [ -z "$observed" ] || fail "prerm changed affinity or stopped the service after $failure"
    done
else
    # The shell renderer can also be exercised on hosts without ucode.
    printf '%b\n' \
        'delay\t5000' \
        'config\tconfig.change\tforkop\t/etc/init.d/forkop\treload\ton_config_change' \
        'interface\tinterface.*.up\twan\t/etc/init.d/forkop\thandle_wan_up\t' \
        'steering-delay\t3000' \
        'steering-config\tconfig.change\tnetwork\t/usr/share/forkop/steering\tevent\t' \
        'steering-config\tconfig.change\tfirewall\t/usr/share/forkop/steering\tevent\t' \
        'steering-raw\tinterface.*\t-\t/usr/share/forkop/steering\tevent\t' \
        'interface\tinterface.*\tlan\t/etc/init.d/forkop\treload\tlan-api-address' \
        'interface\tinterface.*.up\ttestwan\t/etc/init.d/forkop\thandle_wan_up\ttestwan' > "$fixture/plan"
    printf '%s\n' 'SKIP: ucode trigger planner, lifecycle and package hooks'
fi

initd_ucode() { [ "$1" = trigger-plan ] && cat "$fixture/plan"; }
service_triggers > "$fixture/triggers"

cat > "$fixture/expected" <<'EXPECTED'
config:5000:config.change forkop /etc/init.d/forkop reload on_config_change
interface:5000:interface.*.up wan /etc/init.d/forkop handle_wan_up
config:3000:config.change network /usr/share/forkop/steering event
config:3000:config.change firewall /usr/share/forkop/steering event
raw:interface.* 3000 /usr/share/forkop/steering event
interface:5000:interface.* lan /etc/init.d/forkop reload lan-api-address
interface:5000:interface.*.up testwan /etc/init.d/forkop handle_wan_up testwan
EXPECTED
if [ "$(cat "$fixture/expected")" != "$(cat "$fixture/triggers")" ]; then
    cat "$fixture/triggers" >&2
    fail 'procd callbacks or delays differ'
fi
printf '%s\n' 'Packet Steering hook checks passed'
