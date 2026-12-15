#!/usr/bin/env bash
# Real worker, lock implementation, scheduling and Clash client; a local
# curl stub supplies deterministic latency/HTTP responses, no network/core.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
export WORK
worker=
cleanup() {
  if [ -n "$worker" ]; then kill "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
export FORKOP_LIB="$WORK/lib" FORKOP_RUNTIME_STATE_DIR="$WORK/state"
export FORKOP_CONFIG_FILE="$WORK/uci/forkop" FORKOP_CONFIG_BACKUP_ROOT="$WORK/backup"
export FORKOP_PENDING_RELOAD_FILE="$WORK/state/reload.pending" FORKOP_SERVICE_INIT="$WORK/init"
export FORKOP_RELOAD_LOCK_DIR="$WORK/state/reload"
cp -R forkop/files/usr/lib "$FORKOP_LIB"
# OpenWrt ash accepts rc.common's high descriptor; Debian dash does not.
# The synthetic service job does not inherit an rc.common descriptor.
if [ "$(sh -c 'echo ok 1000>&-' 2>/dev/null || true)" != ok ]; then
    sed -i 's/ 1000>\&- / /g' "$FORKOP_LIB/service/initd.uc"
fi
export FORKOP_LATENCY_TEST_LOCK_DIR="$WORK/state/manual" FORKOP_AUTOMATIC_LATENCY_TEST_LOCK_DIR="$WORK/state/auto"
export FORKOP_UCI_CONFIG_DIR="$WORK/uci" FORKOP_UCI_SAVE_DIR="$WORK/saved"
export PATH="$WORK:$PATH"
mkdir -p "$WORK/state/section-cache" "$WORK/uci" "$WORK/saved"
printf "config settings 'settings'\n" >"$WORK/uci/forkop"
cat >"$WORK/active.json" <<'JSON'
{"experimental":{"clash_api":{"external_controller":"127.0.0.1:9090"}},"outbounds":[
  {"type":"vless","tag":"primary"},{"type":"trojan","tag":"reserve/sub"},{"type":"socks","tag":"third"},
  {"type":"direct","tag":"direct-out"},{"type":"direct","tag":"vpn-interface","bind_interface":"wg0"},
  {"type":"block","tag":"block"},{"type":"selector","tag":"nested","outbounds":["primary"]}
]}
JSON
printf '%s\n' "$WORK/active.json" >"$WORK/state/xrust-config-path"
cat >"$WORK/state/section-cache/main.json" <<'JSON'
{"priorityGroups":{
  "p1":{"tag":"p1","health_url":"https://health.invalid/a","active_check_interval":"1s","check_timeout":"1s","levels":[{"outbounds":["primary"]},{"outbounds":["reserve/sub","direct-out","block","nested","vpn-interface"]}]},
  "p2":{"tag":"p2","health_url":"https://health.invalid/a","active_check_interval":"1s","check_timeout":"1s","levels":[{"outbounds":["primary"]},{"outbounds":["reserve/sub"]}]},
  "p3":{"tag":"p3","health_url":"https://health.invalid/b","active_check_interval":"1s","check_timeout":"1s","levels":[{"outbounds":["third"]},{"outbounds":["reserve/sub","not-applied"]}]}
}}
JSON
cat >"$WORK/curl" <<'MOCK'
#!/bin/sh
set -eu
case " $* " in
  *" PUT "*) echo put >>"$WORK/switches"; printf '\n204'; exit 0;;
  *"timeout=1000"*) echo active >>"$WORK/active-checks"; printf '{"delay":40}'; exit 0;;
esac
test "$1" = --max-time && test "$2" = 3.5
test "$3" = -G && test "$4" = -fs
test "$6" = --data-urlencode && test "$8" = --data-urlencode
test "$9" = timeout=3000
mkdir "$WORK/probe.running" || { touch "$WORK/overlap"; exit 1; }
trap 'rmdir "$WORK/probe.running"' EXIT
tag=${5%/delay}
tag=${tag##*/}
url=${7#url=}
printf '%s %s\n' "$tag" "$url" >>"$WORK/probes"
if [ "$tag" = reserve%2Fsub ] && [ ! -f "$WORK/last-success" ]; then
    # Inspect the cache while the HTTP response is still outstanding.
    ucode -e '
      let d=json(require("fs").readfile(ARGV[0]));
      assert(d.latest["reserve/sub"].pending > 0, "missing in-flight marker");
      if (ARGV[1] == "https://health.invalid/b")
          assert(d.groups.p1["reserve/sub"] == 123 && d.groups.p2["reserve/sub"] == 123 &&
                 !d.groups.p3?.["reserve/sub"], "first URL not published separately");
    ' "$WORK/state/priority-latency.json" "$url" || exit 1
    echo "$url" >>"$WORK/marked"
fi
if [ ! -f "$WORK/unblock" ]; then
    # Keep one display GET outstanding long enough for an active probe.
    timeout 6 sh -c 'while ! test -f "$WORK/unblock"; do sleep 0.02; done'
fi
[ ! -f "$WORK/fail-display" ] || exit 22
if [ -f "$WORK/replaced-display" ]; then echo '{"delay":999}'; exit 0; fi
case "$url" in */a) echo '{"delay":123}';; */b) echo '{"delay":456}';; *) exit 1;; esac
MOCK
cat >"$WORK/init" <<'INIT'
#!/bin/sh
set -eu
test ! -d "$FORKOP_RELOAD_LOCK_DIR"
printf '%s\n' "$*" >"$WORK/handed-off"
rm -f "$FORKOP_PENDING_RELOAD_FILE"
INIT
chmod +x "$WORK/curl" "$WORK/init"
p() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/priority.uc" "$@"; }
state() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/state.uc" "$@"; }
# Verify the real clock calculation without sleeping for 30 minutes.
p display-schedule-fixture 100 1 | ucode -e 'let s=json(require("fs").stdin.read("all")); exit(s.first==115 && s.next==1900 ? 0 : 1);'
p display-schedule-fixture 100 0 | ucode -e 'let s=json(require("fs").stdin.read("all")); exit(s.next==101 ? 0 : 1);'
state acquire-runtime-dir-lock "$FORKOP_LATENCY_TEST_LOCK_DIR" "$$"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/priority.uc" worker &
worker=$!
timeout 8 sh -c 'while ! test -s "$WORK/active-checks"; do sleep 0.02; done'
sleep 16
test ! -f "$WORK/probes"
state release-runtime-dir-lock "$FORKOP_LATENCY_TEST_LOCK_DIR"
timeout 5 sh -c 'while ! test -d "$WORK/probe.running"; do sleep 0.02; done'
for lock in "$FORKOP_RELOAD_LOCK_DIR" "$FORKOP_LATENCY_TEST_LOCK_DIR" "$FORKOP_AUTOMATIC_LATENCY_TEST_LOCK_DIR"; do
  if state acquire-runtime-dir-lock "$lock" "$$"; then echo "probe did not serialize $lock" >&2; exit 1; fi
done
# The separate display probe remains blocked while active checks continue.
before=$(wc -l <"$WORK/active-checks")
BEFORE="$before" timeout 4 sh -c 'while [ "$(wc -l <"$WORK/active-checks")" -le "$BEFORE" ]; do sleep 0.03; done'
test -d "$WORK/probe.running"
test "$(wc -l <"$WORK/switches")" = 3
if ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/initd.uc" reload-begin-fixture on_config_change $$ 1 1 ""; then
    echo "reload overlapped a display probe" >&2
    exit 1
fi
grep -q '^reason=on_config_change' "$FORKOP_PENDING_RELOAD_FILE"
test ! -e "$WORK/handed-off"
touch "$WORK/unblock"
timeout 4 sh -c 'while ! test -s "$WORK/handed-off"; do sleep 0.02; done'
grep -qx 'reload pending' "$WORK/handed-off"
timeout 10 sh -c 'while ! test -s "$WORK/state/priority-latency.json" || test -d "$WORK/state/priority-latency.lock"; do sleep 0.02; done'
cat >"$WORK/expected" <<'EXPECTED'
primary https://health.invalid/a
reserve%2Fsub https://health.invalid/a
reserve%2Fsub https://health.invalid/b
third https://health.invalid/b
vpn-interface https://health.invalid/a
EXPECTED
sort "$WORK/probes" | diff -u "$WORK/expected" -
test "$(wc -l <"$WORK/marked")" = 2
! grep -q '"pending"' "$WORK/state/priority-latency.json" || exit 1
test ! -e "$WORK/overlap"
ucode -L "$FORKOP_LIB" -e '
  let d=require("core.common").read_json_file(ARGV[0]);
  exit(d.groups.p1["reserve/sub"]==123 && d.groups.p2["reserve/sub"]==123 &&
       d.groups.p3["reserve/sub"]==456 && d.latest["reserve/sub"].delay==456 ? 0 : 1);
' "$WORK/state/priority-latency.json"
# An immediate second iteration represents the next due sweep. Fail every
# display GET while continuing to pass the real Priority worker's checks.
cp "$WORK/state/priority-latency.json" "$WORK/last-success"
touch "$WORK/fail-display"
birth=$(ucode -L "$FORKOP_LIB" -e 'print(require("core.process_identity").start_ticks(ARGV[0]));' "$worker")
p display-worker "$worker" "$((birth + 1))"
test "$(wc -l <"$WORK/probes")" = 5
p display-worker "$worker" "$birth"
test "$(wc -l <"$WORK/probes")" = 10
cmp "$WORK/last-success" "$WORK/state/priority-latency.json"
test "$(wc -l <"$WORK/switches")" = 3
# Simulate a config writer bypassing the normal reload lock. A reused tag
# in the replacement runtime must not receive the old in-flight result.
rm -f "$WORK/fail-display" "$WORK/unblock"
touch "$WORK/replaced-display"
p display-worker "$worker" "$birth" &
replacement_probe=$!
timeout 5 sh -c 'while ! test -d "$WORK/probe.running"; do sleep 0.02; done'
sed 's/"tag":"primary"/"tag":"primary","server":"new.invalid"/' "$WORK/active.json" >"$WORK/new.json"
mv "$WORK/new.json" "$WORK/active.json"
touch "$WORK/unblock"
wait "$replacement_probe"
test "$(wc -l <"$WORK/probes")" = 11
cmp "$WORK/last-success" "$WORK/state/priority-latency.json"
kill "$worker"
wait "$worker" 2>/dev/null || true
worker=
p stop-runtime
test ! -e "$WORK/state/priority-latency.json"
echo 'Priority dashboard sweep: timing, lock deferral, live checks, deduplication, timeout and cleanup passed'
