#!/bin/sh
set -eu
umask 077
dir=${FORKOP_SUPPORT_DIR:-/var/run/forkop/support}
lite=${FORKOP_SUPPORT_LITE_DIR:-/usr/lib/forkop-support}
lib=${FORKOP_SUPPORT_LIB_DIR:-/usr/lib/forkop/support}
session_lib=$lib
cli=tailscale
daemon=tailscaled
daemon_pid=
daemon_start=
guard_pid=
lease=
auth_pid=
phase=stopped
error=
address=
free_kib=0
required_kib=0
session_id=
attempts=0
bad_since=0
next_attempt=0
hostname="forkop-support-$(cat /proc/sys/kernel/hostname)"
uptime_seconds() { cut -d. -f1 /proc/uptime; }
deadline=0
state() {
    printf '{"schema":2,"session_id":"%s","phase":"%s","deadline":%s,"error":"%s","free_kib":%s,"required_kib":%s,"recovery_attempts":%s,"address":"%s"}\n' "$session_id" "$phase" "$deadline" "$error" "$free_kib" "$required_kib" "$attempts" "$address" > "$dir/status.new" || return 1
    mv "$dir/status.new" "$dir/status.json"
}
# Stop parents before walking their children so a cancelled CLI cannot spawn
# a late helper. All tracked processes belong exclusively to this worker.
kill_tree() {
    kill -STOP "$1" 2>/dev/null || return 0
    for child in $(cat "/proc/$1/task/$1/children" 2>/dev/null); do kill_tree "$child"; done
    kill -KILL "$1" 2>/dev/null || true
}
event() {
    # RAM only, fixed messages without raw CLI output or credentials.
    printf '%s %s attempt=%s\n' "$(uptime_seconds)" "$1" "$attempts" >> "$dir/recovery.log"
}
within_session() {
    if [ -f "$dir/cancelled" ] || [ "$(uptime_seconds)" -ge "$deadline" ]; then phase=stopped; exit 0; fi
    if [ -n "${guard_pid:-}" ] && ! same_process "$guard_pid" "$guard_start"; then
        phase=failed; error='Tailscale session guard exited'; exit 1
    fi
}
# Bound even a hung local API command, and check expiry while it runs.
run_cli() {
    within_session
    limit=$(( $(uptime_seconds) + $1 )); shift
    "$cli" --socket="$dir/socket" "$@" > "$dir/check.json" 2>/dev/null &
    auth_pid=$!
    track_cli
    while kill -0 "$auth_pid" 2>/dev/null; do
        within_session
        if [ "$(uptime_seconds)" -ge "$limit" ]; then
            kill_tree "$auth_pid"; wait "$auth_pid" 2>/dev/null || true
            auth_pid=; return 1
        fi
        sleep 1
    done
    rc=0; wait "$auth_pid" || rc=$?
    auth_pid=
    within_session
    return "$rc"
}
# Only an explicitly configured Tailscale IPv4 peer; never enumerate the tailnet.
load_peer() {
    peer=${FORKOP_SUPPORT_OPERATOR_IP-$(uci -q get forkop.settings.support_operator_ip 2>/dev/null || true)}
    case "$peer" in ''|*[!0-9.]*) peer=; return;; esac
    old_ifs=$IFS; IFS=.; set -- $peer; IFS=$old_ifs
    if [ "$#" -ne 4 ]; then peer=; return; fi
    if [ "$peer" != "$1.$2.$3.$4" ]; then peer=; return; fi
    for octet in "$@"; do
        case "$octet" in ''|0[0-9]*) peer=; return;; esac
        if [ "${#octet}" -gt 3 ] || [ "$octet" -gt 255 ]; then peer=; return; fi
    done
    if [ "$1" -ne 100 ] || [ "$2" -lt 64 ] || [ "$2" -gt 127 ]; then peer=; fi
}
probe_peer() {
    if run_cli 7 ping --c=1 --timeout=5s --until-direct=false "$peer"; then
        event peer-ping-ok
    else
        event peer-ping-failed
        if [ "$(uptime_seconds)" -ge "$next_netcheck" ]; then
            next_netcheck=$(( $(uptime_seconds) + 300 ))
            if run_cli 10 netcheck; then event peer-netcheck-completed; else event peer-netcheck-failed; fi
            if run_cli 7 ping --c=1 --timeout=5s --until-direct=false "$peer"; then event peer-ping-ok; else event peer-ping-failed; fi
        fi
    fi
    # A failed peer probe is not evidence that coordination or SSH has failed.
    next_peer_check=$(( $(uptime_seconds) + 60 ))
}
# Linux starttime is field 22. comm may contain spaces and closing brackets.
process_start() {
    case "$1" in ''|0*|1|*[!0-9]*) return 1;; esac
    IFS= read -r stat_line 2>/dev/null < "/proc/$1/stat" || return 1
    set -- ${stat_line##*) }
    [ "$#" -ge 20 ] && [ "$1" != Z ] && [ "$1" != X ] || return 1
    proc_start=${20}
}
same_process() {
    process_start "$1" && [ "$proc_start" = "$2" ]
}
track_cli() {
    if [ -n "${lease:-}" ] && process_start "$auth_pid"; then
        printf '%s %s %s\n' "$session_id" "$auth_pid" "$proc_start" > "$dir/cli-owner"
    fi
}
stop_daemon() {
    if [ -n "$daemon_pid" ] && same_process "$daemon_pid" "$daemon_start"; then
        kill -KILL "$daemon_pid" 2>/dev/null || true
    fi
}
# The guard owns the daemon from its first instruction. Never rely on the
# worker's EXIT trap alone: procd or the OOM killer may send SIGKILL.
guard_daemon() {
    trap - EXIT
    trap ':' TERM INT HUP
    set +e
    # fd 8 was opened by the shell for this guard alone. Never recreate the
    # lease by pathname after the worker has disarmed it during cancellation.
    if ! same_process "$worker_pid" "$worker_start"; then
        case "$(cat "$dir/status.json" 2>/dev/null)" in
            *"\"$session_id\""*) [ ! -f "$lease" ] || cleanup;;
            *) rm -f "$lease";;
        esac
        return 0
    fi
    if [ ! -f "$dir/operation" ]; then rm -f "$lease"; return 0; fi
    "$daemon" --tun=userspace-networking --state=mem: --statedir="$dir" --socket="$dir/socket" --port=0 --no-logs-no-support 8>&- >"$dir/daemon.log" 2>&1 &
    daemon_pid=$!
    if process_start "$daemon_pid"; then
        daemon_start=$proc_start
        if ! printf '%s %s\n' "$daemon_pid" "$daemon_start" >&8; then
            stop_daemon
        fi
    fi
    exec 8>&-
    while [ -f "$lease" ] && same_process "$worker_pid" "$worker_start"; do
        IFS=' .' read -r now rest < /proc/uptime || now=$deadline
        if [ "$now" -ge "$deadline" ] || [ -f "$dir/cancelled" ]; then
            stop_daemon
            # Give a responsive worker time to revoke the key and reap its CLI.
            for delay in 1 2 3; do
                [ -f "$lease" ] && same_process "$worker_pid" "$worker_start" || break
                sleep 1
            done
            if [ -f "$lease" ] && same_process "$worker_pid" "$worker_start"; then
                kill -KILL "$worker_pid" 2>/dev/null
            fi
        fi
        sleep 1
    done
    stop_daemon
    wait "$daemon_pid" 2>/dev/null
    # A nonempty lock prevents request handlers from reusing this workspace
    # until revocation is complete. A normal worker disarms us as its last step.
    [ -f "$lease" ] || return 0
    if [ -f "$dir/cli-owner" ] && read -r owner pid started < "$dir/cli-owner" &&
        [ "$owner" = "$session_id" ] && same_process "$pid" "$started"; then
        kill_tree "$pid"
    fi
    phase=stopped
    cleanup
}
cleanup() {
    trap - EXIT
    trap '' TERM INT
    # A full tmpfs must not abort revocation or leave the daemon running.
    set +e
    case "$phase" in starting|connected|degraded|recovering) phase=stopped;; esac
    state
    # Guard death may interrupt startup before our first successful poll.
    if [ -z "$daemon_pid" ] && [ -n "$lease" ] && [ -s "$lease" ]; then
        read -r daemon_pid daemon_start < "$lease" || daemon_pid=
    fi
    stop_daemon
    # Keep the directory locked, but reject a delayed SSH add which has not
    # acquired its key-file lock yet when the worker dies.
    if [ -n "$lease" ] && [ -f "$lease" ]; then printf '%s' '' > "$lease"; fi
    if [ -n "$lease" ] && ! ucode "$session_lib/ssh-access.uc" remove >/dev/null 2>&1; then
        phase=failed; error='Temporary SSH authorization cleanup failed'
    fi
    [ -z "$auth_pid" ] || kill_tree "$auth_pid"
    [ -z "$auth_pid" ] || wait "$auth_pid" 2>/dev/null || true
    if [ "$phase" = failed ] && [ -n "$daemon_pid" ]; then
        FORKOP_SUPPORT_DIR="$dir" ucode "$lib/auth-diagnostic.uc" >/dev/null 2>&1 || true
    fi
    rm -f "$dir/daemon.log" "$dir/auth.log"
    rm -f "$dir/lite.download"
    rm -f "$dir/auth.key" "$dir/socket" "$dir/operation" "$dir/lite-session"
    rm -f "$dir/health.uc" "$dir/ssh-access.uc"
    rm -f "$dir/check.json" "$dir/cli-owner"
    state
    [ -z "$lease" ] || rm -f "$lease"
    [ -z "$guard_pid" ] || wait "$guard_pid" 2>/dev/null || true
    rmdir "$dir/lock" 2>/dev/null || true
}
trap cleanup EXIT
trap 'phase=stopped; exit 0' TERM INT
# Only the API may choose an operation, session ID and expiry. Never substitute
# a new lifetime or fall through to a different operation on incomplete input.
handoff=$(FORKOP_SUPPORT_DIR="$dir" ucode -e '
    let fs = require("fs");
    let dir = getenv("FORKOP_SUPPORT_DIR");
    let op = fs.readfile(dir + "/operation");
    let state = json(fs.readfile(dir + "/status.json") || "{}");
    let now = int(split(fs.readfile("/proc/uptime") || "0", " ")[0]);
    let phases = { start: "starting", install: "installing",
        "remove-lite": "removing", "remove-package": "removing" };
    if (!phases[op] || state?.operation !== op || state.phase !== phases[op] ||
        state.schema !== 2 || fs.stat(dir + "/lock")?.type != "directory" ||
        type(state.session_id) != "string" ||
        !match(state.session_id, /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/) ||
        type(state.deadline) != "int" || now <= 0 ||
        state.deadline <= now || state.deadline > now + 1800) exit(1);
    printf("%s %s %d", op, state.session_id, state.deadline);
' 2>/dev/null) || { phase=failed; error='Invalid support operation'; exit 1; }
set -- $handoff
[ "$#" = 3 ] || { phase=failed; error='Invalid support operation'; exit 1; }
operation=$1 session_id=$2 deadline=$3
within_session
rm -f "$dir/auth-detail.txt"
: > "$dir/recovery.log"
. "$lib/lite-install.sh"
if lite_installed; then
    cli="$lite/tailscale"
    daemon="$lite/tailscaled"
elif { [ -e "$lite" ] || [ -L "$lite" ]; } && [ "$operation" != install ]; then
    phase=failed; error='Tailscale Lite installation changed'; exit 1
fi
if [ "$operation" = remove-lite ] || [ "$operation" = remove-package ]; then
    phase=removing; state
    if [ "$operation" = remove-lite ]; then
        if ! remove_lite; then phase=failed; exit 1; fi
        phase=stopped; exit 0
    fi
    if [ -e "$lite" ] || [ -L "$lite" ]; then
        phase=failed; error='Tailscale installation changed'; exit 1
    fi
    # Recheck immediately before the transaction; never stop another instance.
    if /etc/init.d/tailscale enabled >/dev/null 2>&1; then
        phase=failed; error='Stop and disable the existing Tailscale service before removing it'; exit 1
    fi
    for proc in /proc/[0-9]*/cmdline; do
        args=$(tr '\000' ' ' 2>/dev/null < "$proc") || continue
        executable=${args%% *}
        case "${executable##*/}" in
            tailscaled) phase=failed; error='Stop and disable the existing Tailscale service before removing it'; exit 1;;
        esac
    done
    if command -v apk >/dev/null 2>&1; then
        apk del tailscale >/dev/null 2>&1 || { phase=failed; error='Tailscale removal failed'; exit 1; }
    else
        opkg remove tailscale >/dev/null 2>&1 || { phase=failed; error='Tailscale removal failed'; exit 1; }
    fi
    phase=stopped; exit 0
fi
if [ "$operation" = install ]; then
    : > "$dir/package.log"
    phase=installing; state
    # Only provision an absent installation. Never upgrade or stop a user's client.
    if command -v tailscale >/dev/null 2>&1 || command -v tailscaled >/dev/null 2>&1; then
        phase=failed; error='An existing Tailscale installation needs manual repair'; exit 1
    fi
    if ! install_lite; then phase=failed; exit 1; fi
    phase=stopped; exit 0
fi
[ "$operation" = start ] && [ -s "$dir/auth.key" ] || { phase=failed; error='Missing temporary auth key'; exit 1; }
phase=starting; state
if [ "$cli" = "$lite/tailscale" ]; then
    # The guard and worker both need revocation during package replacement.
    /bin/cp "$lib/health.uc" "$lib/ssh-access.uc" "$dir/" || {
        phase=failed; error='Cannot prepare Tailscale Lite session'; exit 1
    }
    session_lib=$dir
fi
worker_pid=$$
process_start "$worker_pid"
worker_start=$proc_start
lease="$dir/lock/$session_id"
guard_daemon 8>"$lease" &
guard_pid=$!
process_start "$guard_pid"
guard_start=$proc_start
count=0
while :; do
    within_session
    if [ -s "$lease" ] && read -r daemon_pid daemon_start < "$lease"; then
        same_process "$daemon_pid" "$daemon_start" || { within_session; phase=failed; error='Tailscale failed to start'; exit 1; }
        [ ! -S "$dir/socket" ] || break
    fi
    count=$((count + 1)); [ "$count" -lt 15 ] || { phase=failed; error='Tailscale startup timed out'; exit 1; }
    sleep 1
done
# Credentials only enter tailscale via a root-readable file, never argv.
"$cli" --socket="$dir/socket" up --hostname="$hostname" --accept-dns=false --accept-routes=false --netfilter-mode=off --auth-key="file:$dir/auth.key" --timeout=60s >"$dir/auth.log" 2>&1 &
auth_pid=$!
track_cli
auth_deadline=$(( $(uptime_seconds) + 60 ))
[ "$auth_deadline" -le "$deadline" ] || auth_deadline=$deadline
while kill -0 "$auth_pid" 2>/dev/null; do
    within_session
    [ "$(wc -c < "$dir/daemon.log")" -le 262144 ] || : > "$dir/daemon.log"
    if [ "$(uptime_seconds)" -ge "$auth_deadline" ]; then
        phase=failed; error='Tailscale authorization failed or timed out'; exit 1
    fi
    sleep 1
done
if ! wait "$auth_pid"; then
    auth_pid=; within_session; phase=failed; error='Tailscale authorization failed or timed out'; exit 1
fi
auth_pid=
rm -f "$dir/auth.key"
within_session
FORKOP_SUPPORT_LEASE="$lease" ucode "$session_lib/ssh-access.uc" add >/dev/null 2>&1 || { phase=failed; error='Temporary SSH authorization failed'; exit 1; }
if [ "$cli" = "$lite/tailscale" ]; then
    printf '%s\n' "$session_id" > "$dir/lite-session"
fi
load_peer
next_peer_check=0
next_netcheck=0
# Successful up is not sufficient evidence of healthy coordination.
next_check=0
while [ "$(uptime_seconds)" -lt "$deadline" ]; do
    within_session
    [ "$(wc -c < "$dir/daemon.log")" -le 262144 ] || : > "$dir/daemon.log"
    same_process "$daemon_pid" "$daemon_start" || { within_session; phase=failed; error='Tailscale connection process exited'; exit 1; }
    now=$(uptime_seconds)
    if [ "$now" -ge "$next_check" ]; then
        if run_cli 5 status --json && address=$(ucode "$session_lib/health.uc" "$dir/check.json"); then
            if [ "$phase" != connected ]; then event control-healthy; fi
            phase=connected; error=; bad_since=0; state
        else
            address=
            now=$(uptime_seconds)
            if [ "$bad_since" = 0 ]; then bad_since=$now; event control-unhealthy; fi
            phase=degraded; error='Tailscale control connection is unhealthy'; state
            if [ "$((now - bad_since))" -ge "${FORKOP_SUPPORT_HEALTH_GRACE:-60}" ] && [ "$now" -ge "$next_attempt" ] && [ "$attempts" -lt 3 ]; then
                attempts=$((attempts + 1))
                next_attempt=$((now + ${FORKOP_SUPPORT_RECOVERY_INTERVAL:-120}))
                phase=recovering; error=; state; event recovery-started
                # Same daemon, same socket/preferences, no auth key, no SSH add.
                if run_cli 5 down && run_cli 22 up --timeout=20s --accept-dns=false --accept-routes=false --hostname="$hostname" --netfilter-mode=off; then
                    event recovery-command-completed
                else
                    event recovery-command-failed
                fi
                phase=degraded; error='Tailscale control connection is unhealthy'; state
                if [ "$attempts" -eq 3 ]; then event recovery-limit-reached; fi
            fi
        fi
        next_check=$(( $(uptime_seconds) + ${FORKOP_SUPPORT_HEALTH_INTERVAL:-10} ))
    fi
    # Coordination can be degraded while a peer path remains usable. Probe the
    # authorized session without granting SSH or changing its health phase.
    if { [ "$phase" = connected ] || [ "$phase" = degraded ]; } && [ -n "$peer" ] && [ "$(uptime_seconds)" -ge "$next_peer_check" ]; then
        probe_peer
    fi
    sleep 1
done
phase=stopped
