#!/bin/sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="$ROOT/forkop/files/usr/lib"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

{
    cat <<'UC'
const GRACE_SECONDS = 0, FAILURE_SECONDS = 2, INTERVAL_SECONDS = 1, UPDATE_CHECK_INTERVAL_SECONDS = 60;
const BIN_PATH = "forkop", LIB_DIR = "/lib";
const RULESET_GUARD = "ruleset-guard";
const CONFIG_NAME = "forkop";
const TRANSPORT_UC = "proxy_transport.uc", TRANSPORT_UPGRADE_LOCK = "upgrade", TRANSPORT_RETRY_SECONDS = 2;
let uci = { reload: () => true };
let service_bypass = { selected: () => [], reconcile: () => true };
let now = 0, kind, guarded, recoveries, commands;
let transport_marker, transitioning_now, transport_warnings;
let constants = {};
let fs = { stat: (path) => path == TRANSPORT_UPGRADE_LOCK && transport_marker ? {} : null };
function clock(monotonic) { return [now, 0]; }
function active() { return true; }
function transitioning() { return transitioning_now; }
function xrust_runtime_kind() { return type(kind) == "array" ? kind[now] : kind; }
function transition_guard_present() { return guarded; }
function recover_runtime() { recoveries++; guarded = false; return 0; }
function log(message) { if (index(message, "Zapret transport hold") >= 0) transport_warnings++; }
function quote(value) { return value; }
function system(command) { push(commands, command); return 1; }
function resume_due_latency_test() {}
function sleep(milliseconds) { assert(milliseconds == 1000); now++; if (now > 4) die("fixture complete"); }
UC
    sed -n '/^function main(/,/^}/p' "$LIB/service/watchdog.uc"
    cat <<'UC'
for (let fixture in [
    { kind: "ambiguous", guarded: false, expected: 0 },
    { kind: "deleted", expected: 0, replacements: 1 },
    { kind: ["deleted", "ambiguous", "deleted", "deleted", "deleted"], expected: 0, replacements: 1 },
    { kind: ["deleted", "deleted", "current", "deleted", "deleted"], expected: 0, replacements: 2 },
    { kind: ["deleted", "deleted", "ambiguous", "current", "current"], expected: 0, replacements: 1 },
    { kind: "deleted", transitioning: true, expected: 0 },
    { kind: "absent", guarded: false, expected: 1 },
    { kind: "current", guarded: true, expected: 1 },
    { kind: "current", transport_marker: true, expected: 0, transport_retries: 3 },
    { kind: "current", transport_marker: true, transitioning: true, expected: 0 },
    { kind: "current", transport_marker: true, lite: true, expected: 0 }
]) {
    now = 0;
    kind = fixture.kind;
    guarded = fixture.guarded;
    recoveries = 0;
    commands = [];
    transport_marker = fixture.transport_marker;
    transitioning_now = fixture.transitioning;
    constants.FORKOP_LITE = fixture.lite;
    transport_warnings = 0;
    try { main(); } catch (e) { assert(e.message == "fixture complete", e.message); }
    assert(recoveries == fixture.expected, "incorrect recovery for " + kind);
    if (fixture.replacements) {
        assert(length(commands) == fixture.replacements, "unexpected replacement count for " + kind);
        for (let command in commands)
            assert(join(" ", command) == "ucode -L /lib /lib/service/initd.uc restart-deleted-service",
                "replacement must recheck ownership under lock");
        continue;
    }
    let retries = fixture.transport_retries || 0;
    assert(length(commands) == retries, "unexpected guarded transport recovery attempts");
    for (let command in commands)
        assert(command == "ucode proxy_transport.uc recover >/dev/null 2>&1", "watchdog invoked an operator command");
    assert(transport_warnings == (retries ? 1 : 0), "recovery failure should be logged once");
}
UC
} >"$WORK/watchdog.uc"
ucode "$WORK/watchdog.uc"

{
    cat <<'UC'
const LIB_DIR = "/lib", UI_UC = "ui", RELOAD_LOCK_DIR = "reload", PACKAGE_UPGRADE_QUIESCE_FILE = "marker";
let held = false, marker = null, checks = 0, status = 0;
let fs = { stat: (path) => path == "marker" ? marker : null };
let locks = { held: () => held };
function system(command) {
    assert(join(" ", command) == "ucode -L /lib ui package-upgrade-transition-active");
    checks++;
    return status;
}
UC
    sed -n '/^function transitioning(/,/^}/p' "$LIB/service/watchdog.uc"
    cat <<'UC'
assert(!transitioning() && checks == 0, "idle watchdog started ui.uc");
marker = {};
assert(transitioning() && checks == 1, "live marker ignored");
status = 1;
assert(!transitioning() && checks == 2, "stale marker treated as active");
held = true;
assert(transitioning() && checks == 2, "lock should short circuit the query");
UC
} | ucode -

{
    cat <<'UC'
const LIB_DIR = "/lib", RELOAD_LOCK_DIR = "reload";
let locked = false;
function acquire_start_lock() { locked = true; return true; }
function release_runtime_dir_lock(path) { assert(path == "reload"); locked = false; }
function module_status(path, args) {
    assert(locked && path == "/lib/service/state.uc" && args[0] == "sing-box-deleted-owned-service-runtime");
    return 1;
}
UC
    sed -n '/^function restart_service(/,/^}/p' "$LIB/service/initd.uc"
    cat <<'UC'
assert(restart_service("77", true) == 1 && !locked, "stale replacement request reached restart");
UC
} | ucode -

{
    cat <<'UC'
const TABLE = "ForkopTable", CHAIN = "service_bypass";
let active, snapshots, reads, batches;
function chain_rules() { return active; }
function desired_rules(configured) { return snapshots[reads++]; }
function selected() { return ["steady", "starting"]; }
let fs = {
    popen: function(command, mode) {
        assert(command == "nft -f - 2>/dev/null" && mode == "w");
        return {
            write: function(batch) { push(batches, batch); return length(batch); },
            close: function() { return length(batches) == 1 ? 1 : 0; }
        };
    }
};
UC
    sed -n '/^function build_rules(/,/^}/p;
            /^function rule_commands(/,/^}/p;
            /^function candidate_rules(/,/^}/p;
            /^function reconcile(/,/^}/p' "$LIB/service/bypass.uc"
    cat <<'UC'
let steady = build_rules("steady", { "/services/steady/instance1": 100 });
let starting = build_rules("starting", { "/services/starting/instance1": 200 });
let restarted = build_rules("starting", { "/services/starting/instance1": 201 });
let base = { ...steady, ...starting };
let fresh = { ...steady, ...restarted };
let unstable = { ...base, ...build_rules("flapping", { "/services/flapping/instance1": 300 }) };
reads = 0;
snapshots = [null, {}, base];
assert(candidate_rules(TABLE) == null, "candidate hid unavailable service discovery");
assert(candidate_rules(TABLE) === "", "empty service discovery was not distinguished from failure");
let rules = candidate_rules(TABLE);
assert(index(rules, 'comment "steady:100"') >= 0 && index(rules, 'comment "starting:200"') >= 0,
    "candidate omitted discovered services");

for (let fixture in [
    { first: unstable, latest: base, ok: true, writes: 2, restored: "starting:200" },
    { first: base, latest: fresh, ok: true, writes: 2, restored: "starting:201" },
    { first: base, latest: base, ok: false, writes: 1 },
    { first: base, latest: null, ok: false, writes: 1 },
    { first: base, latest: steady, ok: true, writes: 1 }
]) {
    active = ["steady:100"];
    snapshots = [fixture.first, fixture.latest];
    reads = 0;
    batches = [];
    assert(reconcile(["steady", "starting", "flapping"]) == fixture.ok, "unexpected exclusion reconcile result");
    assert(reads == 2 && length(batches) == fixture.writes, "exclusion reconcile did not retry with a bounded fresh snapshot");
    if (fixture.writes == 2) {
        let batch = batches[1];
        assert(index(batch, "flush chain inet ForkopTable service_bypass\n") == 0, "retry is not a full atomic update");
        assert(index(batch, 'comment "steady:100"') >= 0, "retry lost the steady service exclusion");
        assert(index(batch, 'comment "' + fixture.restored + '"') >= 0, "retry lost the refreshed service exclusion");
        assert(index(batch, 'comment "flapping:300"') < 0, "retry retained the vanished cgroup");
        if (fixture.restored == "starting:201")
            assert(index(batch, 'comment "starting:200"') < 0, "retry retained the old cgroup inode at the same path");
    }
}
UC
} >"$WORK/service-bypass.uc"
ucode "$WORK/service-bypass.uc"

{
    cat <<'UC'
let fs = require("fs");
let common = require("core.common");
let read_json_file = common.read_json_file;
let as_string = common.as_string;
let work = ARGV[0];
const SECTION_CACHE_DIR = work + "/section-cache";
const TRANSITION_RECOVERY_FILE = work + "/journal";
const DNS_FAILOVER_STATE_FILE = work + "/dns-state";
const STATE_UC = "state", SINGBOX_UC = "xrust", UI_UC = "ui";
const WATCHDOG_READY_FILE = work + "/ready", RELOAD_STOPPED_FILE = work + "/stopped";
const RULESET_GUARD = work + "/ruleset-guard";
const NFT_TABLE_NAME = "forkop";
let guard_chain = false;
function command_success_from_args(args) {
    assert(join(" ", args) == "nft list chain inet forkop guard_forward");
    return guard_chain;
}
const RELOAD_LOCK_DIR = work + "/lock", CONFIG_NAME = "forkop";
let backup = work + "/old-config", section_txn = SECTION_CACHE_DIR + ".reload.42";
let reload_core_transaction = { path: "live", previous_path: "old", published: false };
let list_change_rollback_dir = "snapshot", nft_candidate_batch_file = "batch";
let calls = [], guarded = true, ambiguous = false, kind = "absent", dns_status = 0;
function start_sing_box_and_wait() { push(calls, "retry-guarded-core"); return 0; }
function owner_pid() { return fs.readlink("/proc/self"); }
function transition_guard_present() { return guarded; }
function remove_file(path) { if (path) fs.unlink(path); }
function write_file(path, value) { return fs.writefile(path, value) != null; }
function log_message() {}
function module_output() { return kind; }
function module_success(module, args) {
    if (args[0] == "sing-box-process-conflict") return ambiguous;
    if (args[0] == "package-upgrade-transition-active") return false;
    push(calls, args[0]);
    return true;
}
function release_reload_lock() { push(calls, "release"); }
function config_get() { return "0"; }
function stop_candidate_reload_workers() { push(calls, "stop-workers"); }
function nft_candidate_finish() { push(calls, "discard-nft-candidate"); }
function finish_reload_section_cache(restore) { push(calls, "restore-section-cache"); return true; }
function finish_list_change_files(restore) { push(calls, "restore-list-snapshot"); return true; }
function restore_guarded_singbox_runtime(path, guard_active) {
    assert(fs.readfile(path) == "last known good" && guard_active, "prior state lost before guarded rollback");
    push(calls, "restore-core");
    guarded = false;
    return true;
}
function restore_reload_workers(path) {
    assert(fs.readfile(path + ".dns-failover") == "old DNS state", "prior DNS worker state was lost");
    push(calls, "restore-workers");
}
function discard_singbox_config_stage(path) { push(calls, "discard-stage"); }
function discard_reload_config_backup(path) { push(calls, "discard-backup"); }
function stop_main(allow_conflict, keep_guard) {
    assert(allow_conflict == false, "automatic recovery allowed stopping an unowned process");
    assert(!!keep_guard == guard_chain, "failed cold startup removed interception");
    push(calls, "stop-owned-runtime");
    guarded = false;
    fs.unlink(WATCHDOG_READY_FILE);
    return 0;
}
function dnsmasq_restore_fail_safe() { push(calls, "restore-dnsmasq"); return dns_status; }
function mark_runtime_stopped_clean() { push(calls, "clean"); return 0; }
UC
    sed -n '/^function cleanup_failed_runtime(/,/^}/p;
            /^function transition_owner_start_ticks(/,/^}/p;
            /^function record_guarded_reload(/,/^}/p;
            /^function clear_guarded_reload_recovery(/,/^}/p;
            /^function recover_interrupted_section_cache(/,/^}/p;
            /^function recover_guarded_reload(/,/^}/p;
            /^function watchdog_recover(/,/^}/p' "$LIB/service/lifecycle.uc"
    cat <<'UC'
fs.writefile(backup, "last known good");
fs.writefile(DNS_FAILOVER_STATE_FILE, "old DNS state");
fs.mkdir(SECTION_CACHE_DIR);
fs.writefile(SECTION_CACHE_DIR + "/old", "previous cache");
assert(record_guarded_reload("stage", backup, section_txn));
assert(recover_guarded_reload() == 2 && length(calls) == 0, "live transition owner was interrupted");

let journal = read_json_file(TRANSITION_RECOVERY_FILE);
journal.start_ticks = "0";
common.write_private_json_file(TRANSITION_RECOVERY_FILE, journal);
ambiguous = true;
assert(recover_guarded_reload() == 2 && length(calls) == 0, "recovery touched a competing runtime");
ambiguous = false;

fs.mkdir(section_txn);
assert(fs.rename(SECTION_CACHE_DIR, section_txn + "/previous"));
assert(recover_guarded_reload() == 0, "orphaned guard was not recovered");
assert(join(",", calls) == "stop-workers,discard-nft-candidate,finish-section-cache,restore-list-snapshot,restore-core,restore-workers,discard-stage,discard-backup", "wrong recovery order");
assert(fs.readfile(SECTION_CACHE_DIR + "/old") == "previous cache", "interrupted cache rename was not undone");
assert(fs.stat(TRANSITION_RECOVERY_FILE) == null && !guarded, "completed rollback left recovery state");

calls = [];
guarded = true;
assert(recover_guarded_reload() == 1 && !guarded, "orphaned pre-journal guard was never cleaned up");
assert(join(",", calls) == "stop-owned-runtime,restore-dnsmasq,clean", "fallback skipped managed DNS cleanup");

calls = [];
dns_status = 7;
fs.writefile(WATCHDOG_READY_FILE, "1\n");
assert(watchdog_recover() == 7, "dnsmasq failure was lost");
assert(index(calls, "clean") < 0 && fs.stat(WATCHDOG_READY_FILE) != null, "failed restore was marked clean or stopped retrying");

calls = [];
guard_chain = true;
assert(cleanup_failed_runtime() == 1 && !length(calls), "installed guard removed without its marker");
assert(cleanup_failed_runtime(true) == 1 && join(",", calls) == "stop-owned-runtime,restore-dnsmasq",
    "failed start retained a partial core that would suppress the next WAN retry");
assert(fs.stat(WATCHDOG_READY_FILE) == null && guard_chain);
calls = [];
fs.writefile(WATCHDOG_READY_FILE, "1\n");
guard_chain = false;
fs.writefile(RULESET_GUARD, "{}");
assert(watchdog_recover() == 0 && join(",", calls) == "acquire-runtime-dir-lock,retry-guarded-core,release",
    "SRS outage removed interception");

calls = [];
kind = "ambiguous";
assert(watchdog_recover() == 2 && index(calls, "stop-owned-runtime") < 0, "ownership was not rechecked after acquiring the lock");
UC
} >"$WORK/lifecycle.uc"
ucode -L "$LIB" "$WORK/lifecycle.uc" "$WORK"
echo 'Watchdog ownership, service exclusion retry, interrupted guard rollback, transport hold recovery and DNS retry checks passed'
