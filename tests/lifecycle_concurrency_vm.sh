#!/bin/sh
# Run with FORKOP_TEST_VM=1 on a dedicated OpenWrt VMware guest with Forkop X.
set -eu
# shellcheck source=tests/helpers/list_lifecycle_vm.sh
. "$(dirname "$0")/helpers/list_lifecycle_vm.sh"

list_fixture_begin
add_subscription_fixture
uci set forkop.settings.log_level=warn
uci set forkop.settings.latency_test_url="$fixture_url/health"
uci commit forkop
. "$(dirname "$0")/helpers/runtime_idle.sh"

reload_lock=${FORKOP_RELOAD_LOCK_DIR:-/var/run/forkop.reload.lock}
fetch_lock=${FORKOP_SUBSCRIPTION_UPDATE_LOCK_DIR:-$runtime_state/subscription-update.lock}.fetch
latency_lock=${FORKOP_AUTOMATIC_LATENCY_TEST_LOCK_DIR:-$runtime_state/automatic-latency-test.lock}
pending_reload=${FORKOP_PENDING_RELOAD_FILE:-$runtime_state/reload.pending}

runtime_log_level() { jsonfilter -i "$work/config.json" -e '@.log.level'; }

reload_diagnostics() {
    printf 'Reload settings log.level=%s, Xrust log.level=%s\n' \
        "$(uci -q get forkop.settings.log_level)" "$(runtime_log_level)" >&2
    for path in "$reload_lock" "$fetch_lock" "$latency_lock"; do
        if [ -f "$path/pid" ]; then
            owner=$(cat "$path/pid")
            case "$owner" in
                ''|0*|*[!0-9]*) owner=invalid ;;
            esac
            printf 'Lock %s owner=%s\n' "${path##*/}" "$owner" >&2
        else
            printf 'Lock %s has no owner file\n' "${path##*/}" >&2
        fi
    done
    for path in "$pending_reload" "$pending_reload.applying"; do
        if [ -e "$path" ]; then printf 'Marker %s exists\n' "${path##*/}" >&2; fi
    done
    if [ -s "$work/reload.log" ]; then tail -n 12 "$work/reload.log" >&2; fi
    logread -e forkop |
        grep -E 'Reloading Forkop|Applying reload changes|Reload skipped|Reload refused|Hot reload|Automatic latency test.*(yield|deferred)|runtime state is incomplete' |
        tail -n 14 >&2
}

ui_job=
ui_job_finished() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/ui.uc" service-action-status "$ui_job" > "$work/job-status.json" &&
        [ "$(jsonfilter -i "$work/job-status.json" -e '@.running')" = false ]
}
request_ui_restart() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/ui.uc" service-action-async restart > "$work/job-start.json" ||
        fail "LuCI backend rejected the synthetic restart: $(jsonfilter -i "$work/job-start.json" -e '@.message')"
    ui_job=$(jsonfilter -i "$work/job-start.json" -e '@.job_id')
    [ -n "$ui_job" ] || fail 'the LuCI backend returned no action job'
}

stage 'LuCI restart completes through its tracked backend'
start_forkop
assert_ready
wait_for_idle_runtime "$FORKOP_LIB"
request_ui_restart
wait_for 90 ui_job_finished || fail 'LuCI restart job did not finish'
test "$(jsonfilter -i "$work/job-status.json" -e '@.success')" = true ||
    fail "LuCI restart failed: $(jsonfilter -i "$work/job-status.json" -e '@.message')"
ui_job=
assert_ready

stage 'an updated subscription publishes its added outbound'
grep -Fq 'Fixture-A' "$work/config.json"
printf 'socks5://127.0.0.1:19093#Fixture-B\n' >> "$work/www/subscription.txt"
updates subscription-update voice
assert_ready
grep -Fq 'Fixture-B' "$work/config.json" || fail 'new subscription outbound was not published'

stage 'a settings reload can finish during subscription prefetch'
# Publishing a changed proxy set schedules an automatic latency sweep, which
# also takes the reload lock. Its target stays local, and it completes before
# we measure whether a direct subscription fetch blocks a settings reload.
wait_for_idle_runtime "$FORKOP_LIB"
test "$(runtime_log_level)" = warn
printf 'socks5://127.0.0.1:19092#Fixture-A\n' > "$work/www/subscription.txt"
printf 'subscription.txt\n' > "$work/hold"
updates subscription-update voice > "$work/update.log" 2>&1 &
update_pid=$!
wait_for 30 test -s "$work/reached" || fail 'subscription updater did not reach its held download'
test -s "$fetch_lock/pid" || fail 'the direct subscription prefetch lock is missing'
uci set forkop.settings.log_level=info
uci commit forkop
initd reload-service on_config_change "$$" > "$work/reload.log" 2>&1 &
reload_pid=$!
reload_applied() { test "$(runtime_log_level)" = info && core_ready; }
# Direct prefetch holds the fetch lock only. The runtime lock belongs to
# lifecycle until it finishes applying the new UCI settings.
if ! wait_for 35 reload_applied; then
    reload_diagnostics
    fail 'settings reload did not apply while subscription prefetch was held'
fi
kill -0 "$update_pid" 2>/dev/null || fail 'subscription worker exited before release'
test -s "$fetch_lock/pid" || fail 'the prefetch finished before settings reload applied'
grep -Fq 'Fixture-B' "$work/config.json" || fail 'an in-flight fetch replaced the active nodes prematurely'
rm -f "$work/hold"
wait "$update_pid"
update_pid=
wait "$reload_pid"
reload_pid=
assert_ready
grep -Fq 'Fixture-A' "$work/config.json"
if grep -Fq 'Fixture-B' "$work/config.json"; then fail 'removed outbound survived the subscription update'; fi
reload_applied || fail 'subscription update reverted the concurrent UCI change'
dns_fixture_ok || fail 'DNS stopped working after the coordinated update'
echo 'PASS: the LuCI restart completes and subscription prefetch does not block or undo settings reload'
