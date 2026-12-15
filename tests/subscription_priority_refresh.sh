#!/usr/bin/env bash
# Full CLI through real UCI, subscription parser/cache, generator and stage
# commit. No live provider or router: fake curl, ownership, Clash API, Xrust
# version, HUP ACK and workers all live under the temporary fixture root.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d)
export WORK
trap 'rm -rf "$WORK"' EXIT
export FORKOP_LIB="$WORK/lib" REAL_LIB="$PWD/forkop/files/usr/lib"
cp -R forkop/files/usr/lib "$FORKOP_LIB"
export FORKOP_UCI_CONFIG_DIR="$WORK/uci" FORKOP_UCI_SAVE_DIR="$WORK/saved"
export FORKOP_RUNTIME_STATE_DIR="$WORK/state" FORKOP_STATE_UC="$WORK/state.uc"
export TMP_XRUST_FOLDER="$WORK/core" TMP_SING_BOX_FOLDER="$WORK/core"
export TMP_SUBSCRIPTION_FOLDER="$WORK/core/subscriptions"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK/cache"
export FORKOP_XRUST_BIN="$WORK/xrust" FORKOP_VERSION=3.2.5
export TMPDIR="$WORK" FORKOP_RULESET_CACHE_DIR="$WORK/rules"
mkdir -p "$WORK/uci" "$WORK/saved" "$WORK/state/section-cache" "$WORK/core/subscriptions" "$WORK/cache" "$WORK/rules"
export PATH="$WORK:$PATH"
printf '#!/bin/sh\n[ "$1" = version ] || exit 1\necho "xrust version 0.1.50"\n' >"$WORK/xrust"
printf '#!/bin/sh\necho "$@" >&2\n' >"$WORK/logger"
chmod +x "$WORK/xrust" "$WORK/logger"
cat > "$WORK/lib/diagnostics/runtime.uc" <<'UC'
if (ARGV[0]!="clash-api" || ARGV[1]!="get_proxies") exit(0);
let live = getenv("SELECTED") || "Main-priority-ok-out";
print(sprintf("%J", {proxies:{"Main-out":{type:"Selector", now:live, all:["Main-priority-ok-out","Main-priority-wr-out"]}}}));
UC
cat > "$WORK/uci/forkop" <<EOF
config settings 'settings'
    option config_path '$WORK/active.json'
    option service_listen_address '127.0.0.1'
    option log_level 'debug'
config section 'Main'
    option action 'connection'
    option enabled '1'
config subscription_url 'first'
    option section 'Main'
    option url 'https://fixture.example/sub'
config subscription_url 'second'
    option section 'Main'
    option url 'https://fixture.example/second'
config priority_group 'wr'
    option section 'Main'
    option name 'WRultra1'
config priority_level 'missing'
    option group 'wr'
    option name 'Missing'
    option order '0'
    option filter_mode 'include'
    list include_outbounds 'Lost'
config priority_group 'ok'
    option section 'Main'
    option name 'Other'
config priority_level 'working'
    option group 'ok'
    option order '0'
    option name 'Primary'
    option filter_mode 'include'
    list include_outbounds 'Working'
EOF
echo '{"outbounds":[{"type":"vless","tag":"Working","server":"one.example","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001"}]}' >"$WORK/sub.json"
sed 's/Working/Lost/g;s/one.example/two.example/g' "$WORK/sub.json" >"$WORK/old-second"
echo '{"outbounds":[{"type":"selector","tag":"Main-out","outbounds":["Main-priority-ok-out","Main-priority-wr-out"]}]}' >"$WORK/active.json"
echo 10 >"$WORK/state/cache-format"
echo 9 >"$WORK/cache/cache-format"
src="$TMP_SUBSCRIPTION_FOLDER/Main-subscription-1"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/parser.uc" normalize-content "$WORK/sub.json" "$src.json"
printf 'https://fixture.example/sub\n' >"$src.url"
printf 'INCY/3.2.5' >"$src.user_agent"
second="$TMP_SUBSCRIPTION_FOLDER/Main-subscription-2"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/parser.uc" normalize-content "$WORK/old-second" "$second.json"
printf 'https://fixture.example/second\n' >"$second.url"
printf 'INCY/3.2.5' >"$second.user_agent"
export FORKOP_RELOAD_LOCK_DIR="$WORK/lock" FORKOP_RULESET_RUNTIME_CACHE_DIR="$WORK/rules-run"
export FORKOP_PRIORITY_UC="$WORK/state.uc" FORKOP_DNS_FAILOVER_UC="$WORK/state.uc"
cat >"$WORK/state.uc" <<'UC'
// Preserve the real reload lock and owner PID. Only service/process status
// and worker lifecycle are synthetic.
let locks = require("core.locks");
if (index(ARGV[0], "acquire-runtime-dir-lock") == 0)
    exit(locks.acquire(ARGV[1], ARGV[2]) ? 0 : 1);
if (ARGV[0] == "release-runtime-dir-lock")
    locks.release(ARGV[1]);
if (getenv("STOPPED") == "1") {
    if (index(["sing-box-service-running", "sing-box-current-owned-service-runtime"], ARGV[0]) >= 0)
        exit(1);
    if (index(["start-runtime", "start-managed-sing-box-runtime"], ARGV[0]) >= 0)
        require("fs").writefile(getenv("WORK") + "/started", "1");
}
exit(0);
UC
cp "$WORK/state.uc" "$WORK/lib/service/state.uc"
cat >"$WORK/lib/service/hot_reload.uc" <<'UC'
if (ARGV[0] == "plan") print("hot");
if (ARGV[0] == "apply")
    exit(system([ "sh", getenv("WORK") + "/race" ]) == 0 ? 0 : 1);
exit(0);
UC
cat >"$WORK/race" <<'SH'
#!/bin/sh
set -eu
# Deterministically enter the public LuCI command after selector reread and
# before the mocked reload acknowledgment. The PUT must never reach curl.
export FORKOP_LIB="$REAL_LIB"
if ucode forkop/files/usr/bin/forkop clash_api set_group_proxy Main-out Main-priority-wr-out >"$WORK/busy"; then
    echo "manual selection entered the reload window" >&2
    exit 1
fi
grep -q 'busy' "$WORK/busy"
test ! -f "$WORK/put"
# A rollback/worker inside the owner must still be able to restore a choice.
ucode -L "$REAL_LIB" "$REAL_LIB/diagnostics/runtime.uc" clash-api set_group_proxy Main-out Main-priority-ok-out >"$WORK/trusted"
test -f "$WORK/put"
mv "$WORK/put" "$WORK/trusted-put"
SH
echo "$WORK/active.json" >"$WORK/state/xrust-config-path"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/generator.uc" generate-config "$WORK/active.json" 127.0.0.1
cp "$WORK/active.json.section-cache/Main.json" "$WORK/state/section-cache/Main.json"
cp "$WORK/state/section-cache/Main.json" "$WORK/original-section"
cat >"$WORK/curl" <<'SH'
#!/bin/sh
set -eu
while [ $# -gt 0 ]; do
  case "$1" in
      -X)
          if [ "$2" = PUT ]; then
              echo PUT >>"$WORK/put"
              # A reload cannot reclaim a lock during the reverse race, either.
              if ucode -L "$REAL_LIB" "$REAL_LIB/service/state.uc" acquire-runtime-dir-lock "$FORKOP_RELOAD_LOCK_DIR" "$$"; then
                  echo "lock stolen" >"$WORK/lock-stolen"
                  exit 1
              fi
              printf '\n204'
              exit 0
          fi;;
      -D) printf "HTTP/1.1 200 OK\r\nProfile-Title: Candidate\r\n\r\n" >"$2";;
      -o) output=$2;;
      --config) profile=$2;;
  esac
  shift
done
if grep -q 'fixture.example/second' "$profile"; then
    cp "$WORK/second-body" "$output"
else
    cp "$WORK/body" "$output"
fi
SH
chmod +x "$WORK/curl"
sed 's/Lost/OtherNode/g;s/two.example/three.example/g' "$WORK/old-second" >"$WORK/second-body"
sed 's/Working/Renamed/g' "$WORK/sub.json" >"$WORK/body"
run() { ucode forkop/files/usr/bin/forkop subscription_update Main; }
manual() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/updates.uc" subscription-prepare-only Main; }
timestamp_state() {
    find "$WORK/state" -name '*.timestamp' -exec sha256sum {} + | sort
}
saved=$(sha256sum "$src.json" "$second.json")
if SELECTED=Main-priority-wr-out run; then echo 'Selected failed group should block'; exit 1; fi
test "$saved" = "$(sha256sum "$src.json" "$second.json")"
grep -q Working "$WORK/uci/forkop"
test ! -f "$WORK/cache/Main.filter-bindings"
test ! -f "$WORK/cache/.priority-omissions"
test ! -f "$WORK/cache/Main-subscription-1.json"
test ! -f "$WORK/cache/Main-subscription-2.json"
cmp "$WORK/original-section" "$WORK/state/section-cache/Main.json"
mv "$WORK/state/section-cache/Main.json" "$WORK/old-section"
if SELECTED=Main-priority-wr-out run; then echo 'Selected failed group should block'; exit 1; fi
test ! -f "$WORK/state/section-cache/Main.json"
cp "$WORK/original-section" "$WORK/state/section-cache/Main.json"
echo 'PASS CLI rejection and rollback'
run
test -s "$WORK/trusted-put"
FORKOP_LIB="$REAL_LIB" ucode forkop/files/usr/bin/forkop clash_api set_group_proxy Main-out Main-priority-ok-out >"$WORK/manual"
test -s "$WORK/put"
test ! -e "$WORK/lock-stolen"
test ! -d "$FORKOP_RELOAD_LOCK_DIR"
echo 'PASS user selection and acknowledged subscription reload are mutually exclusive'
grep -q Renamed "$src.json"
grep -q OtherNode "$second.json"
grep -q Renamed "$WORK/uci/forkop"
grep -q Renamed "$WORK/cache/Main.filter-bindings"
test -f "$WORK/cache/.priority-omissions"
grep -q 'Main-priority-ok-out' "$WORK/active.json"
if grep -Eq 'Main-priority-wr-out|OtherNode' "$WORK/active.json"; then
    echo "Missing group or unfiltered peer in runtime" >&2
    exit 1
fi
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" prepare-config-stage 0 1 1 "" "$WORK/rebuild.json" "$WORK/active.json"
test -s "$WORK/rebuild.json"
echo 'PASS CLI inactive group, UCI migration and rebuild'
# Changed standby source, still no Lost node. Recheck the previous choice
# without running Xrust, then simulate a real loss of all RAM caches.
export STOPPED=1
cp "$WORK/active.json" "$WORK/active-before-stop"
cp "$WORK/cache/.priority-omissions" "$WORK/previous-permit"
sed -i 's/three.example/changed.example/' "$WORK/second-body"
run
grep -q changed.example "$WORK/cache/Main-subscription-2.json"
test -s "$WORK/cache/.priority-omissions"
if cmp -s "$WORK/previous-permit" "$WORK/cache/.priority-omissions"; then
    echo "offline change was not bound to a new source revision" >&2
    exit 1
fi
# The separate LuCI Manual Restart cache preparation uses the same
# validation, but must not advance the automatic update schedule.
timestamps=$(timestamp_state)
test -n "$timestamps"
cp "$WORK/cache/.priority-omissions" "$WORK/pre-manual-permit"
sed -i 's/changed.example/manual.example/' "$WORK/second-body"
manual
grep -q manual.example "$WORK/cache/Main-subscription-2.json"
test -s "$WORK/cache/.priority-omissions"
if cmp -s "$WORK/pre-manual-permit" "$WORK/cache/.priority-omissions"; then
    echo "manual restart left an outdated source revision in the permit" >&2
    exit 1
fi
test "$timestamps" = "$(timestamp_state)"
echo 'PASS LuCI manual-restart preparation rechecks cache without advancing timestamps'
# Losing the selected sibling must instead restore the last bootable state.
cp "$WORK/cache/.priority-omissions" "$WORK/renewed"
cp "$WORK/body" "$WORK/good"
sed -i 's/Renamed/Unavailable/g;s/one.example/different.example/g' "$WORK/body"
if run; then echo "lost selected sibling accepted while stopped" >&2; exit 1; fi
cmp "$WORK/renewed" "$WORK/cache/.priority-omissions"
grep -q Renamed "$src.json"
grep -q Renamed "$WORK/cache/Main-subscription-1.json"
cmp "$WORK/active-before-stop" "$WORK/active.json"
test ! -f "$WORK/started"
cp "$WORK/good" "$WORK/body"
cp "$WORK/curl" "$WORK/mock-curl"
echo 'PASS stopped refresh renewed the original choice only; unsafe change rolled back'
mv "$TMP_SUBSCRIPTION_FOLDER" "$WORK/old"
mv "$WORK/state/section-cache" "$WORK/oldsection"
printf '#!/bin/sh\nexit 1\n' >"$WORK/curl"
chmod +x "$WORK/curl"
cp "$WORK/cache/Main.filter-bindings" "$WORK/before-start"
sed -i '1i config section "disabled"\n option enabled "0"\n' "$WORK/uci/forkop"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" prepare-caches startup 0 1
cmp "$WORK/before-start" "$WORK/cache/Main.filter-bindings"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" prepare-config-stage 0 1 1 "" "$WORK/cold-start.json" "$WORK/active.json"
test -s "$WORK/cold-start.json"
echo 'PASS CLI cache restored from persistent after simulated restart'
grep -q manual.example "$second.json"
grep -q Main-priority-ok-out "$WORK/cold-start.json"
if grep -q Main-priority-wr-out "$WORK/cold-start.json"; then exit 1; fi
# If the group recovers during an offline refresh, no permit is needed.
cp "$WORK/mock-curl" "$WORK/curl"
cp "$WORK/old-second" "$WORK/second-body"
run
test ! -e "$WORK/cache/.priority-omissions"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" prepare-config-stage 0 1 1 "" "$WORK/recovered.json" "$WORK/active.json"
grep -q Main-priority-wr-out "$WORK/recovered.json"
test ! -f "$WORK/started"
echo 'PASS recovered standby is available again after a stopped-service refresh'

# No prior permit remains once WRultra1 has recovered. Healthy changes
# can still be saved; losing a Priority group for the first time while
# stopped must not silently poison startup or grant an offline omission.
sed -i 's/two.example/healthy.example/' "$WORK/second-body"
run
grep -q healthy.example "$WORK/cache/Main-subscription-2.json"
test ! -e "$WORK/cache/.priority-omissions"
saved=$(sha256sum "$src.json" "$second.json" "$WORK/cache"/Main-subscription-*.json \
    "$WORK/cache/Main.filter-bindings" "$WORK/state/section-cache/Main.json" "$WORK/uci/forkop")
timestamps=$(timestamp_state)
sed -i 's/Lost/OnlyOther/g;s/healthy.example/invalid.example/' "$WORK/second-body"
for update in run manual; do
    if "$update"; then echo "$update accepted a first offline omission" >&2; exit 1; fi
    test "$saved" = "$(sha256sum "$src.json" "$second.json" "$WORK/cache"/Main-subscription-*.json \
        "$WORK/cache/Main.filter-bindings" "$WORK/state/section-cache/Main.json" "$WORK/uci/forkop")"
    test "$timestamps" = "$(timestamp_state)"
    test ! -e "$WORK/cache/.priority-omissions"
done
mv "$TMP_SUBSCRIPTION_FOLDER" "$WORK/after-recovered-sources"
mv "$WORK/state/section-cache" "$WORK/after-recovered-section"
printf '#!/bin/sh\nexit 1\n' >"$WORK/curl"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" prepare-caches startup 0 1
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" prepare-config-stage 0 1 1 "" "$WORK/healthy-start.json" "$WORK/active.json"
grep -q healthy.example "$WORK/healthy-start.json"
grep -q Main-priority-wr-out "$WORK/healthy-start.json"
grep -q Main-priority-ok-out "$WORK/healthy-start.json"
test ! -f "$WORK/started"
echo 'PASS first offline loss is rejected through both entry points; healthy flash boots'

# A live candidate with healthy groups and no prior marker has already
# passed generation. After ACK, a second probe may be unavailable; it
# must not roll the feed back under a live runtime that already accepted it.
unset STOPPED
cp "$WORK/healthy-start.json" "$WORK/active.json"
cp "$WORK/mock-curl" "$WORK/curl"
sed -i 's/OnlyOther/Lost/g;s/invalid.example/live-healthy.example/' "$WORK/second-body"
rm -f "$WORK/put"
cat >>"$WORK/race" <<'ACK'
touch "$WORK/hup-ack"
ACK
cat >"$WORK/xrust" <<'XRUST'
#!/bin/sh
[ "$1" = version ] && [ ! -f "$WORK/hup-ack" ] || exit 1
echo "xrust version 0.1.50"
XRUST
run
test -f "$WORK/hup-ack"
grep -q live-healthy.example "$WORK/cache/Main-subscription-2.json"
grep -q live-healthy.example "$WORK/active.json"
test ! -e "$WORK/cache/.priority-omissions"
echo 'PASS healthy live refresh needs no second probe after acknowledgment'

# A config-change reload queued behind the reverse race must be handed off
# after releasing the selector lock, on both successful and rejected PUT.
export FORKOP_CONFIG_FILE="$WORK/uci/forkop" FORKOP_SERVICE_INIT="$WORK/init"
export FORKOP_PENDING_RELOAD_FILE="$WORK/state/reload.pending"
export FORKOP_CONFIG_BACKUP_ROOT="$WORK/backup"
cp "$REAL_LIB/diagnostics/runtime.uc" "$FORKOP_LIB/diagnostics/runtime.uc"
# BusyBox ash on OpenWrt understands rc.common's high descriptor; Debian
# dash cannot close FD 1000. The host fixture has no rc.common descriptor.
if [ "$(sh -c 'echo ok 1000>&-' 2>/dev/null || true)" != ok ]; then
    sed -i 's/ 1000>\&- / /g' "$FORKOP_LIB/service/initd.uc"
fi
cat >"$WORK/init" <<'INIT'
#!/bin/sh
set -eu
test ! -d "$FORKOP_RELOAD_LOCK_DIR"
printf '%s\n' "$*" >"$WORK/reload-handed-off"
INIT
cat >"$WORK/curl" <<'CURL'
#!/bin/sh
set -eu
case "$*" in *"-X PUT"*) ;; *) exit 1;; esac
echo ready >"$WORK/put-ready"
read -r status <"$WORK/put-finish"
printf '\n%s' "$status"
CURL
chmod +x "$WORK/init" "$WORK/curl"
mkfifo "$WORK/put-finish"
for status in 204 400; do
    rm -f "$WORK/put-ready" "$WORK/reload-handed-off" "$FORKOP_PENDING_RELOAD_FILE"
    timeout 6 ucode forkop/files/usr/bin/forkop clash_api set_group_proxy Main-out Main-priority-wr-out >"$WORK/manual-queued.json" &
    put_pid=$!
    timeout 4 sh -c 'while ! test -s "$WORK/put-ready"; do sleep 0.02; done'
    if ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/initd.uc" reload-begin-fixture on_config_change $$ 1 1 ""; then
        echo 'reload overtook manual selector PUT' >&2
        exit 1
    fi
    grep -q '^reason=on_config_change' "$FORKOP_PENDING_RELOAD_FILE"
    test ! -f "$WORK/reload-handed-off"
    HTTP_STATUS="$status" timeout 3 sh -c 'printf "%s\n" "$HTTP_STATUS" >"$WORK/put-finish"'
    if wait "$put_pid"; then
        test "$status" = 204
    else
        test "$status" = 400
        grep -q bad_request "$WORK/manual-queued.json"
    fi
    timeout 4 sh -c 'while ! test -s "$WORK/reload-handed-off"; do sleep 0.02; done'
    grep -qx 'reload pending' "$WORK/reload-handed-off"
    test ! -d "$FORKOP_RELOAD_LOCK_DIR"
    # The detached init.d job, not the selector writer, owns the request.
    test -f "$FORKOP_PENDING_RELOAD_FILE"
done
echo 'PASS queued config-change reload handed off after both selector outcomes'
