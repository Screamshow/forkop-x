#!/bin/sh
set -eu
repo="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
work="$(mktemp -d)"
export FORKOP_LIB="$repo/forkop/files/usr/lib"
export FORKOP_SERVICE_INIT="$work/init"
export FORKOP_START_RETRY_PID_FILE="$work/retry.pid"
export RETRY_LOG="$work/calls"
retry() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/initd.uc" "$@"; }
cat >"$FORKOP_SERVICE_INIT" <<'SH'
#!/bin/sh
echo "$1" >>"$RETRY_LOG"
SH
chmod +x "$FORKOP_SERVICE_INIT"
sleep 30 &
other=$!
trap 'kill "$other" 2>/dev/null || true; rm -rf "$work"' EXIT
marker="$FORKOP_START_RETRY_PID_FILE"
for record in "$other" "$other 0" "$other $(awk '{print $22}' "/proc/$other/stat")"; do
    echo "$record" >"$marker"
    retry cancel-scheduled-start-retry
    kill -0 "$other"
    test ! -e "$marker"
done

# A stale PID must not suppress a new retry. Scheduling twice keeps one worker.
echo "$other 0" >"$marker"
retry schedule-start-retry "$marker" 5
read -r pid ticks <"$marker"
test "$pid" != "$other"
test "$ticks" = "$(awk '{print $22}' "/proc/$pid/stat")"
retry schedule-start-retry "$marker" 5
test "$(cat "$marker")" = "$pid $ticks"
echo "$pid 0" >"$marker"
retry cancel-scheduled-start-retry
kill -0 "$pid"
echo "$pid $ticks" >"$marker"
retry cancel-scheduled-start-retry
test ! -e "$marker"
for attempt in 1 2 3 4 5; do
    test -e "/proc/$pid/cmdline" && test -n "$(tr '\000' ' ' <"/proc/$pid/cmdline" 2>/dev/null)" || break
    sleep 1
done
test ! -s "$RETRY_LOG"
test ! -e "/proc/$pid/cmdline" || test -z "$(tr '\000' ' ' <"/proc/$pid/cmdline")"
echo 'Forkop start retry identity checks passed'
