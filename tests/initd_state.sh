#!/usr/bin/env bash
set -eo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORKOP_LIB="$ROOT_DIR/forkop/files/usr/lib"
INITD_UC="$FORKOP_LIB/service/initd.uc"
STATE_UC="$FORKOP_LIB/service/state.uc"
INITD="$ROOT_DIR/forkop/files/etc/init.d/forkop"
WORK_DIR="$(mktemp -d)"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

begin_external_body="$(sed -n '/^function begin_external_service_action(/,/^}/p' "$INITD_UC")"
grep -Fq 'service-action-update-pid", job_id, owner_pid_value()' <<<"$begin_external_body" ||
  fail "external service actions must track the live ucode worker"
if grep -Fq 'owner_pid || owner_pid_value()' <<<"$begin_external_body"; then
  fail "external service actions must not track the short-lived rc.common caller"
fi
owner_pid_body="$(sed -n '/^function owner_pid_value(/,/^}/p' "$INITD_UC")"
grep -Fq 'fs.readfile("/proc/self/stat")' <<<"$owner_pid_body" ||
  fail "external service action owner must be the ucode worker itself"
if grep -Fq 'echo $PPID' <<<"$owner_pid_body"; then
  fail "external service action owner must not be a short-lived popen child"
fi
lifecycle_owner_pid_body="$(sed -n '/^function owner_pid(/,/^}/p' "$FORKOP_LIB/service/lifecycle.uc")"
grep -Fq 'fs.readfile("/proc/self/stat")' <<<"$lifecycle_owner_pid_body" ||
  fail "tracked runtime reload must use its live ucode worker pid"
if grep -Fq 'echo $PPID' <<<"$lifecycle_owner_pid_body"; then
  fail "tracked runtime reload must not use a short-lived popen child"
fi

initd_ucode() {
  ucode -L "$FORKOP_LIB" "$INITD_UC" "$@"
}

config_file="$WORK_DIR/forkop"
guard_file="$WORK_DIR/internal-config-change"
sync_file="$WORK_DIR/service-triggers.sync"

printf '%s\n' "config-version=1" >"$config_file"
config_hash="$(md5sum "$config_file" | awk '{print $1}')"

printf '%s\n%s\n' 1000 "$config_hash" >"$guard_file"
initd_ucode initd-guard-matches-current-config "$guard_file" "$config_file" 1010 >/dev/null ||
  fail "valid internal config guard should match current config"
if initd_ucode initd-guard-matches-current-config "$guard_file" "$config_file" 1031 >/dev/null 2>&1; then
  fail "stale internal config guard should not match"
fi

printf '%s\n%s\n' 1000 "$config_hash" >"$guard_file"
initd_ucode initd-should-skip-internal-config-reload on_config_change "$guard_file" "$config_file" on_config_change 1010 >/dev/null ||
  fail "matching internal config guard should skip config-change reload"
[ ! -e "$guard_file" ] ||
  fail "matching internal config guard should be consumed"

printf '%s\n%s\n' 1000 "$config_hash" >"$guard_file"
if initd_ucode initd-should-skip-internal-config-reload manual "$guard_file" "$config_file" on_config_change 1010 >/dev/null 2>&1; then
  fail "manual reload should not be skipped by internal config guard"
fi
[ -e "$guard_file" ] ||
  fail "non-config-change reason should not consume internal config guard"

printf '%s\n%s\n' 1000 "bad-hash" >"$guard_file"
if initd_ucode initd-should-skip-internal-config-reload on_config_change "$guard_file" "$config_file" on_config_change 1010 >/dev/null 2>&1; then
  fail "mismatched internal config guard should not skip reload"
fi
[ ! -e "$guard_file" ] ||
  fail "mismatched internal config guard should be consumed"

printf '%s\n' 1 >"$sync_file"
initd_ucode initd-service-trigger-sync-requested "$sync_file" >/dev/null ||
  fail "service trigger sync marker should request sync"
[ ! -e "$sync_file" ] ||
  fail "service trigger sync marker should be consumed"

printf '%s\n' 0 >"$sync_file"
if initd_ucode initd-service-trigger-sync-requested "$sync_file" >/dev/null 2>&1; then
  fail "service trigger sync marker with value 0 should not request sync"
fi
[ ! -e "$sync_file" ] ||
  fail "service trigger sync marker value 0 should be consumed"

initd_ucode initd-should-ignore-config-change-reload on_config_change on_config_change 0 0 >/dev/null ||
  fail "disabled stopped service should ignore config-change reload"
if initd_ucode initd-should-ignore-config-change-reload manual on_config_change 0 0 >/dev/null 2>&1; then
  fail "manual reload should not be ignored"
fi
if initd_ucode initd-should-ignore-config-change-reload on_config_change on_config_change 1 0 >/dev/null 2>&1; then
  fail "running service should not ignore config-change reload"
fi
initd_ucode initd-should-ignore-config-change-reload on_config_change on_config_change 0 1 >/dev/null ||
  fail "stopped service should ignore config-change reload even when autostart is enabled"
initd_ucode initd-should-queue-config-change-reload on_config_change on_config_change 0 start >/dev/null ||
  fail "config-change reload during service start should be queued"
if initd_ucode initd-should-queue-config-change-reload on_config_change on_config_change 0 "" >/dev/null 2>&1; then
  fail "stopped service without active service action should not queue config-change reload"
fi
if initd_ucode initd-should-queue-config-change-reload on_config_change on_config_change 1 reload >/dev/null 2>&1; then
  fail "running service should not use stopped-service queue path"
fi

pending_file="$WORK_DIR/reload.pending"
ucode -L "$FORKOP_LIB" "$STATE_UC" run-pending-reload-if-requested "$WORK_DIR/missing.pending" /bin/false ||
  fail "absent pending reload must succeed without calling an undefined helper"
if FORKOP_PENDING_RELOAD_FILE="$pending_file" \
  initd_ucode reload-begin-fixture on_config_change 123 0 1 start >/dev/null 2>&1; then
  fail "queued config-change reload should not run immediately while service is starting"
fi
[ -f "$pending_file" ] ||
  fail "config-change reload during service start should create pending reload"
grep -Fq 'reason=on_config_change' "$pending_file" ||
  fail "pending reload should preserve config-change reason"

if FORKOP_PENDING_RELOAD_FILE="$pending_file" \
  initd_ucode reload-begin-fixture pending 123 1 1 start >/dev/null 2>&1; then
  fail "pending reload should not run while another service action is active"
fi
[ -f "$pending_file" ] ||
  fail "pending reload should stay pending while another service action is active"
grep -Fq 'reason=on_config_change' "$pending_file" ||
  fail "pending reload should preserve pending reason while delayed by active action"

{
    cat <<'UCODE'
let fs = require("fs");
const PENDING_RELOAD_FILE = getenv("TEST_PENDING_RELOAD_FILE");
const CLAIMED_RELOAD_FILE = PENDING_RELOAD_FILE + ".applying";
const RELOAD_STOPPED_FILE = PENDING_RELOAD_FILE + ".stopped";
const CONFIG_BACKUP_JOURNAL = PENDING_RELOAD_FILE + ".backup-journal";
const RELOAD_LOCK_DIR = "";
const CONFIG_CHANGE_REASON = "on_config_change";
const CONFIG_FILE = "";
const INTERNAL_CONFIG_TRIGGER_GUARD = "";
const SERVICE_INIT = "";
const SERVICE_TRIGGER_SYNC_FILE = PENDING_RELOAD_FILE + ".sync";
const SERVICE_NAME = "forkop";
const LIB_DIR = "", UI_UC = "";
const PENDING_RELOAD_MAX_RETRIES = 3;
let scheduled = [];
let handed_off = 0;
let reloads = 0;
let lock_available = true;
let lock_held = false;
let locks = { held: function() { return lock_held; } };
function as_string(value) { return "" + value; }
function bool_text(value) { return value == "1"; }
function initd_should_skip_internal_config_reload() { return false; }
function initd_should_queue_config_change_reload() { return false; }
function initd_should_ignore_config_change_reload() { return false; }
function active_service_action_value() { return ""; }
function acquire_runtime_dir_lock() { return lock_available; }
function owner_pid_value() { return "456"; }
function release_runtime_dir_lock() {}
function file_exists(path) { return fs.stat(path) != null; }
function unlink_file(path) { if (file_exists(path)) fs.unlink(path); }
function begin_external_service_action() { return "test-reload"; }
function finish_external_service_action() {}
function initd_service_trigger_sync_requested(file) { return file_exists(file); }
function mark_pending_reload(path, reason) { return fs.writefile(path, "reason=" + reason + "\n"); }
function schedule_pending_reload_retry(attempt) { push(scheduled, attempt); return true; }
function run_pending_reload_if_requested(path) {
    handed_off += file_exists(path) ? 1 : 0;
    return true;
}
function runtime_is_running() { return false; }
function module_status() { return 1; }
function command_from_args(args) { return join(" ", args); }
function command_status(command) {
    assert(index(command, "lifecycle.uc reload pending") >= 0);
    reloads++;
    return 0;
}
function command_success_from_args(args) {
    return args[0] == "logger" || system(args) == 0;
}
UCODE
    sed -n '/^function drain_pending_reload(/,/^}/p; /^function reload_begin_value(/,/^}/p; /^function reload_finish_value(/,/^}/p; /^function reload_service(/,/^}/p' "$INITD_UC"
    cat <<'UCODE'
function claim(reason) {
    let action = reload_begin_value(reason || "pending", "123", "1", "1", "");
    assert(action.action == "run" && !file_exists(PENDING_RELOAD_FILE));
    return action.job_id;
}
let original = "reason=on_config_change\n";
fs.writefile(PENDING_RELOAD_FILE, original);
let job = claim();
assert(fs.readfile(CLAIMED_RELOAD_FILE) == original);
assert(reload_finish_value("pending", job, 7, 0).status == 7);
assert(fs.readfile(PENDING_RELOAD_FILE) == original && !file_exists(CLAIMED_RELOAD_FILE));
assert(length(scheduled) == 1 && scheduled[0] == 1 && handed_off == 0);

job = claim();
fs.writefile(PENDING_RELOAD_FILE, "reason=newer_change\n");
reload_finish_value("pending", job, 7, PENDING_RELOAD_MAX_RETRIES);
assert(fs.readfile(PENDING_RELOAD_FILE) == "reason=newer_change\n");
assert(!file_exists(CLAIMED_RELOAD_FILE) && length(scheduled) == 1 && handed_off == 0);

job = claim();
fs.writefile(SERVICE_TRIGGER_SYNC_FILE, "1\n");
let finished = reload_finish_value("pending", job, 0, 1);
assert(finished.sync && finished.status == 0);
assert(!file_exists(PENDING_RELOAD_FILE) && !file_exists(CLAIMED_RELOAD_FILE));
assert(reload_begin_value("pending", "123", "1", "1", "").action == "skip");

job = claim("list-content");
assert(fs.readfile(CLAIMED_RELOAD_FILE) == "reason=list-content\n");
assert(reload_finish_value("list-content", job, 7, 0).status == 7);
assert(fs.readfile(PENDING_RELOAD_FILE) == "reason=list-content\n" && scheduled[1] == 1);

fs.writefile(PENDING_RELOAD_FILE, original);
job = claim("list-content");
assert(fs.readfile(CLAIMED_RELOAD_FILE) == original);
fs.writefile(SERVICE_TRIGGER_SYNC_FILE, "1\n");
assert(reload_finish_value("list-content", job, 0, 0).sync);
assert(!file_exists(PENDING_RELOAD_FILE) && !file_exists(CLAIMED_RELOAD_FILE));

fs.writefile(CLAIMED_RELOAD_FILE, original);
job = claim();
assert(fs.readfile(CLAIMED_RELOAD_FILE) == original);
assert(reload_finish_value("pending", job, 0, 0).status == 0);
assert(!file_exists(CLAIMED_RELOAD_FILE));

fs.writefile(PENDING_RELOAD_FILE, original);
fs.writefile(RELOAD_STOPPED_FILE, "1\n");
assert(reload_service("pending-retry-1", "123") == 0 && reloads == 0);
assert(fs.readfile(PENDING_RELOAD_FILE) == original);
fs.unlink(RELOAD_STOPPED_FILE);
assert(reload_service("pending-retry-1", "123") == 0 && reloads == 1);
assert(!file_exists(PENDING_RELOAD_FILE) && !file_exists(CLAIMED_RELOAD_FILE));

lock_available = false;
lock_held = true;
assert(reload_begin_value("manual", "123", "1", "1", "").action == "skip");
assert(fs.readfile(PENDING_RELOAD_FILE) == "reason=manual\n" && handed_off == 0);
assert(drain_pending_reload() && handed_off == 0);

lock_held = false;
fs.writefile(CONFIG_BACKUP_JOURNAL, "1\n");
assert(drain_pending_reload() && handed_off == 0);
fs.unlink(CONFIG_BACKUP_JOURNAL);
fs.writefile(RELOAD_STOPPED_FILE, "1\n");
assert(drain_pending_reload() && handed_off == 0);
fs.unlink(RELOAD_STOPPED_FILE);
assert(drain_pending_reload() && handed_off == 1);

// Acquisition failed, but the prior owner released the lock before the
// marker could be published. The queueing process needs to hand it off.
fs.unlink(PENDING_RELOAD_FILE);
assert(reload_begin_value("manual", "123", "1", "1", "").action == "skip");
assert(fs.readfile(PENDING_RELOAD_FILE) == "reason=manual\n" && handed_off == 2);
UCODE
} | TEST_PENDING_RELOAD_FILE="$WORK_DIR/retry.pending" ucode -

(
  export FORKOP_LIB="$WORK_DIR/cli-lib" FORKOP_BIN=/bin/true
  export FORKOP_RELOAD_LOCK_DIR="$WORK_DIR/cli-reload.lock"
  export FORKOP_RUNTIME_STATE_DIR="$WORK_DIR/cli-runtime"
  export FORKOP_CONFIG_BACKUP_ROOT="$WORK_DIR/cli-backup"
  export FORKOP_UCI_STATE_FILE="$WORK_DIR/cli-uci.json"
  export FORKOP_START_RUNTIME_LOCK_WAIT_SECONDS=0
  cli="$ROOT_DIR/forkop/files/usr/bin/forkop"
  mkdir -p "$FORKOP_LIB/service" "$FORKOP_LIB/config" "$FORKOP_CONFIG_BACKUP_ROOT/pending"
  ln -s "$ROOT_DIR/forkop/files/usr/lib/core" "$ROOT_DIR/forkop/files/usr/lib/xrust" \
    "$ROOT_DIR/forkop/files/usr/lib/subscription" "$FORKOP_LIB/"
  sed "s|/usr/share/forkop/steering|$WORK_DIR/steering|g" "$INITD_UC" > "$FORKOP_LIB/service/initd.uc"
  printf '#!/bin/sh\necho "$1" >> "%s"\n' "$WORK_DIR/steering.calls" > "$WORK_DIR/steering"
  chmod +x "$WORK_DIR/steering"
  printf 'print(getenv("TEST_XRUST_PROCESS_COUNT") || "0", "\\n");\n' > "$FORKOP_LIB/service/state.uc"
  cat > "$FORKOP_LIB/config/backup.uc" <<'UCODE'
let fs = require("fs");
let lock = getenv("FORKOP_RELOAD_LOCK_DIR") + "/pid";
assert(ARGV[0] == "recover" && ARGV[1] == "--runtime-lock-held" && trim(fs.readfile(lock)) == ARGV[2]);
assert(ARGV[3] == "--before-start");
print("recover\n");
fs.unlink(getenv("FORKOP_CONFIG_BACKUP_ROOT") + "/pending/state.json");
UCODE
  cat > "$FORKOP_LIB/service/lifecycle.uc" <<'UCODE'
let fs = require("fs");
assert(fs.stat(getenv("FORKOP_RELOAD_LOCK_DIR") + "/pid") != null);
assert(fs.stat(getenv("FORKOP_CONFIG_BACKUP_ROOT") + "/pending/state.json") == null);
print(ARGV[0], "\n");
UCODE
  mkdir "$FORKOP_RELOAD_LOCK_DIR"
  printf '%s\n' "$$" > "$FORKOP_RELOAD_LOCK_DIR/pid"
  for action in start stop restart main; do
    if ucode "$cli" "$action" >/dev/null 2>&1; then
      fail "public $action must respect runtime lock ownership"
    fi
  done
  [ "$(cat "$FORKOP_RELOAD_LOCK_DIR/pid")" = "$$" ] ||
    fail "blocked CLI lifecycle calls must leave the current owner's lock alone"
  rm "$FORKOP_RELOAD_LOCK_DIR/pid"
  rmdir "$FORKOP_RELOAD_LOCK_DIR"
  touch "$FORKOP_CONFIG_BACKUP_ROOT/pending/state.json"
  start_output="$(ucode "$cli" start)" || fail "public start failed during backup recovery"
  [ "$(grep -E '^(recover|start)$' <<<"$start_output")" = $'recover\nstart' ] ||
    fail "public start must recover the interrupted backup under the runtime lock before startup"
  [ "$(ucode "$cli" stop)" = stop ] || fail "public stop must use the locked lifecycle path"
  touch "$FORKOP_CONFIG_BACKUP_ROOT/pending/state.json"
  if TEST_XRUST_PROCESS_COUNT=1 ucode "$cli" main >/dev/null 2>&1; then
    fail "public main must reject startup while an interrupted import has a live runtime"
  fi
  [ -f "$FORKOP_CONFIG_BACKUP_ROOT/pending/state.json" ] && [ ! -e "$FORKOP_RELOAD_LOCK_DIR" ] ||
    fail "public main must keep the recovery journal and release the lock after refusal"
  main_output="$(ucode "$cli" main)" || fail "public main failed during backup recovery"
  [ "$main_output" = $'recover\nmain' ] || fail "public main must recover before running the locked main lifecycle path"
  [ ! -e "$FORKOP_RELOAD_LOCK_DIR" ] || fail "public lifecycle calls must release the runtime lock"
  [ "$(cat "$WORK_DIR/steering.calls")" = $'apply\nrestore\napply' ] ||
    fail "only successful public lifecycle calls may reconcile Packet Steering"
)

start_retry_file="$WORK_DIR/start.retry"
if initd_ucode start-retry-pending "$start_retry_file" >/dev/null 2>&1; then
  fail "missing start retry marker should not be pending"
fi

start_failure_file="$WORK_DIR/start.failure"
if initd_ucode start-failure-blocks-retry "$start_failure_file" >/dev/null 2>&1; then
  fail "missing startup failure marker should not block retry"
fi
printf '%s\n' 'code=ruleset_download_failed' >"$start_failure_file"
initd_ucode start-failure-blocks-retry "$start_failure_file" >/dev/null ||
  fail "rule-set startup failure marker should block retry"
initd_ucode mark-start-retry "$start_retry_file" start_failed >/dev/null ||
  fail "failed start should create WAN retry marker"
initd_ucode start-retry-pending "$start_retry_file" >/dev/null ||
  fail "created start retry marker should be pending"
grep -Fq 'reason=start_failed' "$start_retry_file" ||
  fail "start retry marker should preserve failure reason"
initd_ucode clear-start-retry "$start_retry_file"
if initd_ucode start-retry-pending "$start_retry_file" >/dev/null 2>&1; then
  fail "cleared start retry marker should not be pending"
fi

retry_pid_file="$WORK_DIR/start-retry.pid"
retry_call_file="$WORK_DIR/start-retry.called"
retry_service="$WORK_DIR/forkop-init"
cat >"$retry_service" <<EOF
#!/bin/sh
printf '%s\n' "\$1" >>"$retry_call_file"
EOF
chmod +x "$retry_service"
FORKOP_SERVICE_INIT="$retry_service" \
  FORKOP_START_RETRY_PID_FILE="$retry_pid_file" \
  FORKOP_START_RETRY_DELAY_SECONDS=1 \
  initd_ucode schedule-start-retry >/dev/null ||
  fail "failed start should schedule an automatic retry"
[ -s "$retry_pid_file" ] ||
  fail "scheduled automatic retry should record its worker pid"
for _ in 1 2 3 4 5; do
  [ -s "$retry_call_file" ] && break
  sleep 1
done
grep -Fxq 'retry_start_on_wan_up' "$retry_call_file" ||
  fail "scheduled automatic retry should call the marker-gated retry action"
[ ! -e "$retry_pid_file" ] ||
  fail "automatic retry worker should clear its pid before retrying"

[ "$(initd_ucode retry-start-on-wan-up-action 1 1 1)" = "skip_running" ] ||
  fail "WAN retry should skip when runtime is already running"
[ "$(initd_ucode retry-start-on-wan-up-action 0 0 1)" = "skip_disabled" ] ||
  fail "WAN retry should skip when autostart is disabled"
[ "$(initd_ucode retry-start-on-wan-up-action 0 1 0)" = "skip_no_retry" ] ||
  fail "WAN retry should skip stopped service without failed-start marker"
[ "$(initd_ucode retry-start-on-wan-up-action 0 1 1)" = "start" ] ||
  fail "WAN retry should guarded-start only after a recorded failed start"

initd_ucode initd-should-restore-dnsmasq-on-start-fixture "" 0 >/dev/null ||
  fail "unclean shutdown should request dnsmasq restore on start"
if initd_ucode initd-should-restore-dnsmasq-on-start-fixture triggered 0 >/dev/null 2>&1; then
  fail "triggered start should not restore dnsmasq"
fi
if initd_ucode initd-should-restore-dnsmasq-on-start-fixture "" 1 >/dev/null 2>&1; then
  fail "clean shutdown should not restore dnsmasq"
fi

start_plan="$(initd_ucode start-plan-fixture "" 0 1 "wan vpn0" 123 1)"
case "$start_plan" in
  *"INITD_BIN_OK='1'"* ) ;;
  *) fail "start-plan must expose executable binary state" ;;
esac
if printf '%s\n' "$start_plan" | grep -Fq 'INITD_BADWAN_NETDEV'; then
  fail "start-plan must not emit the unused Bad WAN netdev plan"
fi

start_plan_triggered="$(initd_ucode start-plan-fixture triggered 0 1 "wan vpn0" 123 1)"
if printf '%s\n' "$start_plan_triggered" | grep -Fq 'INITD_BADWAN_NETDEV'; then
  fail "triggered start must not emit the unused Bad WAN netdev plan"
fi

cat >"$WORK_DIR/settings.json" <<'JSON'
{
  "settings": {
    "enable_badwan_interface_monitoring": "1",
    "badwan_monitored_interfaces": [ "wan", "vpn0", "wwan" ],
    "badwan_reload_delay": "3500"
  }
}
JSON
trigger_plan="$(initd_ucode trigger-plan-fixture "$WORK_DIR/settings.json")"
case "$trigger_plan" in
  *"delay	3500"* ) ;;
  *) fail "trigger-plan must emit Bad WAN reload delay" ;;
esac
case "$trigger_plan" in
  *"interface	interface.*.up	vpn0"* ) ;;
  *) fail "trigger-plan must include non-wan Bad WAN interface triggers" ;;
esac
case "$trigger_plan" in
  *"interface	interface.*.up	wan	"*"handle_wan_up"* ) ;;
  *) fail "trigger-plan must route WAN up through the Bad WAN-aware handler" ;;
esac

[ "$(initd_ucode wan-up-action 1 1 0 1)" = "reload" ] ||
  fail "monitored WAN up should reload a running service"
[ "$(initd_ucode wan-up-action 1 1 1 0)" = "skip_running" ] ||
  fail "unmonitored WAN up should not reload a running service"
[ "$(initd_ucode wan-up-action 0 1 1 1)" = "start" ] ||
  fail "stopped monitored WAN up should use the guarded failed-start retry"

for legacy in \
  service_trigger_sync_requested \
  current_config_hash \
  internal_config_guard_matches_current_config \
  should_skip_internal_config_reload \
  should_restore_dnsmasq_on_start; do
  if grep -Fq "$legacy" "$INITD"; then
    fail "init.d must not keep shell decision function $legacy"
  fi
done

grep -Fq 'service/initd.uc' "$INITD" ||
  fail "init.d must delegate init.d decisions to service/initd.uc"
grep -Fq 'start-service' "$INITD" ||
  fail "init.d must start through a complete ucode start entrypoint"
grep -Fq 'mode == "start-service"' "$INITD_UC" ||
  fail "service/initd.uc must expose the complete start entrypoint"
grep -Fq 'stop-service' "$INITD" ||
  fail "init.d must stop through a complete ucode stop entrypoint"
grep -Fq 'mode == "stop-service"' "$INITD_UC" ||
  fail "service/initd.uc must expose the complete stop entrypoint"
grep -Fq 'reload-service' "$INITD" ||
  fail "init.d must reload through a complete ucode reload entrypoint"
grep -Fq 'mode == "reload-service"' "$INITD_UC" ||
  fail "service/initd.uc must expose the complete reload entrypoint"
grep -Fq 'status-service' "$INITD" ||
  fail "init.d status must delegate to service/initd.uc"
grep -Fq 'mode == "status-service"' "$INITD_UC" ||
  fail "service/initd.uc must expose the complete status entrypoint"
grep -Fq 'retry-start-on-wan-up' "$INITD" ||
  fail "init.d WAN retry must delegate to service/initd.uc"
grep -Fq 'mode == "retry-start-on-wan-up"' "$INITD_UC" ||
  fail "service/initd.uc must expose the complete WAN retry entrypoint"
grep -Fq 'mode == "retry-start-on-wan-up-action"' "$INITD_UC" ||
  fail "service/initd.uc must expose the WAN retry decision fixture"
grep -Fq 'schedule_start_retry(START_RETRY_PID_FILE, START_RETRY_DELAY_SECONDS)' "$INITD_UC" ||
  fail "failed service start must schedule a retry even if WAN is already up"
grep -Fq 'start_failure_blocks_retry(START_FAILURE_FILE)' "$INITD_UC" ||
  fail "terminal rule-set source failure must suppress automatic start retry"
grep -Fq 'start_retry_pending(START_RETRY_FILE)' "$INITD_UC" ||
  fail "WAN retry must be gated by a failed-start marker"
service_enabled_line="$(grep -nF 'function service_is_enabled()' "$INITD_UC" | head -n1 | cut -d: -f1)"
retry_start_line="$(grep -nF 'function retry_start_on_wan_up(' "$INITD_UC" | head -n1 | cut -d: -f1)"
[ -n "$service_enabled_line" ] && [ -n "$retry_start_line" ] && [ "$service_enabled_line" -lt "$retry_start_line" ] ||
  fail "service_is_enabled must be declared before retry_start_on_wan_up for ucode runtime calls"
grep -Fq 'trigger-plan' "$INITD" ||
  fail "init.d must get procd trigger plan from service/initd.uc"
grep -Fq 'handle_wan_up' "$INITD" ||
  fail "init.d must expose the Bad WAN-aware WAN-up handler"
if grep -Fq 'eval ' "$INITD"; then
  fail "init.d must not eval ucode-generated shell plans"
fi
if grep -Fq 'runtime_is_running' "$INITD"; then
  fail "init.d must not keep shell runtime status decisions"
fi
if grep -E -n 'FORKOP_(CONFIG_FILE|RELOAD_LOCK_DIR|RUNTIME_STATE_DIR|PENDING_RELOAD_FILE|SERVICE_TRIGGER_SYNC_FILE|INTERNAL_CONFIG_TRIGGER_GUARD|CONFIG_CHANGE_REASON|BIN|SERVICE_INIT)=' "$INITD" >/dev/null 2>&1; then
  fail "init.d must not pass internal orchestration paths through shell env"
fi
if grep -n -E 'require\("uci"\)\.cursor|uci -q|uci", "-q"' "$INITD_UC" >/dev/null 2>&1; then
  fail "service/initd.uc must use core.uci instead of direct UCI cursor/CLI access"
fi
if grep -E -n '(^|[[:space:]])config_(load|get|get_bool|set)[[:space:]]' "$INITD" >/dev/null 2>&1; then
  fail "init.d must not read UCI directly"
fi
if grep -Fq 'FORKOP_STATE_UC' "$INITD" || grep -Fq 'FORKOP_UI_UC' "$INITD" || grep -Fq 'FORKOP_STATUS_UC' "$INITD"; then
  fail "init.d must not orchestrate state/UI/status modules directly"
fi
if grep -Fq 'procd_set_param command "$FORKOP_BIN" start' "$INITD"; then
  fail "init.d must not hand the one-shot start operation to procd as a daemon"
fi
if grep -Fq 'initd-should-' "$STATE_UC"; then
  fail "service/state.uc must not keep init.d decision owner modes"
fi

printf 'init.d state checks passed\n'
