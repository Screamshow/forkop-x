#!/bin/sh
set -eu

if [ "${1:-}" = "--fake-apk-ancestor" ]; then
    printf apk > /proc/self/comm
    owner=$$
    sh -c 'set -e; ucode -L "$FORKOP_LIB" "$FORKOP_TEST_PACKAGE_UC" prerm upgrade; :'
    [ "$(cat "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE")" = "$owner $(awk '{print $22}' /proc/$owner/stat)" ]
    exit $?
fi

root_dir=$(cd "$(dirname "$0")/.." && pwd)
lib_dir="$root_dir/forkop/files/usr/lib"
ui_uc=${FORKOP_TEST_UI_UC:-$lib_dir/service/ui.uc}
package_uc=${FORKOP_TEST_PACKAGE_UC:-$lib_dir/service/package.uc}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export FORKOP_UI_STATE_DIR="$work/ui-state"
export FORKOP_UI_SERVICE_ACTION_DIR="$work/ui-state/service-actions"
export FORKOP_UI_SERVICE_ACTION_LOCK_DIR="$work/ui-state/service-actions.lock"
export FORKOP_UI_LATENCY_ACTION_DIR="$work/ui-state/latency-actions"
export FORKOP_UI_COMPONENT_ACTION_DIR="$work/ui-state/component-actions"
export FORKOP_UI_SUBSCRIPTION_ACTION_DIR="$work/ui-state/subscription-actions"
export FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE="$work/package-upgrade.quiesce"
export FORKOP_PACKAGE_UPGRADE_STATE="$work/package-was-running"
export FORKOP_LIB=${FORKOP_TEST_LIB_DIR:-$lib_dir}
export FORKOP_TEST_PACKAGE_UC="$package_uc"
export FORKOP_INIT=/bin/true
export FORKOP_RT_TABLES="$work/rt_tables"
export FORKOP_PACKAGE_TEST_MODE=1
export FORKOP_UPGRADE_RESTORE_WAIT_SECONDS=1

ui() { ucode -L "$FORKOP_LIB" "$ui_uc" "$@"; }
pkg() { ucode -L "$FORKOP_LIB" "$package_uc" "$@"; }
state() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/state.uc" "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
owner_ticks=$(awk '{print $22}' /proc/$$/stat)

# opkg uses the same prerm action for a force-reinstall and an explicit
# uninstall. Only the latter should disarm the recovery journal.
(
    export FORKOP_PACKAGE_UPGRADE_STATE="$work/remove.state"
    export FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE="$work/remove.quiesce"
    export FORKOP_TEST_RECOVERY="$work/recovery"
    sed 's|^const UPGRADE_RECOVERY_HOOK = .*;$|const UPGRADE_RECOVERY_HOOK = getenv("FORKOP_TEST_RECOVERY");|' \
        "$package_uc" > "$work/remove.uc"
    grep -Fxq 'const UPGRADE_RECOVERY_HOOK = getenv("FORKOP_TEST_RECOVERY");' "$work/remove.uc" || fail 'missing recovery fixture'
    package_uc="$work/remove.uc"
    printf '%s\n' '#!/bin/sh' 'test "$1" = commit && touch "$0.committed"' > "$FORKOP_TEST_RECOVERY"
    chmod 700 "$FORKOP_TEST_RECOVERY"
    FORKOP_OPKG_ROLLBACK=1 pkg prerm remove || fail 'opkg rollback prerm failed'
    test ! -e "$FORKOP_TEST_RECOVERY.committed" || fail 'rollback disarmed recovery prematurely'
    FORKOP_OPKG_ROLLBACK=0 pkg prerm remove || fail 'explicit removal prerm failed'
    test -f "$FORKOP_TEST_RECOVERY.committed" || fail 'explicit removal left recovery armed'
)

printf '100 forkop\n' > "$work/rt_tables"
job=$(ui service-action-begin-if-idle start test) || fail 'could not create active start'
[ -n "$job" ] || fail 'missing job id'
if pkg prerm upgrade >/dev/null 2>&1; then
    fail 'prerm should time out while start is active'
fi
[ ! -e "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE" ] || fail 'quiesce marker remained after timeout'
[ ! -e "$FORKOP_PACKAGE_UPGRADE_STATE" ] || fail 'restore marker remained after timeout'
ui service-action-finish "$job" true done 0 >/dev/null || fail 'could not finish action'
ui begin-package-upgrade-quiesce "$$" >/dev/null || fail 'updater could not claim transition'
[ "$(cat "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE")" = "$$ $owner_ticks" ] || fail 'marker did not bind PID and start ticks'
ui package-upgrade-transition-active || fail 'matching PID and start ticks did not block'
if ui service-action-begin-if-idle reload test >/dev/null 2>&1; then
    fail 'service action was allowed after upgrade transition claim'
fi
pkg prerm upgrade >/dev/null 2>&1 || fail 'prerm should proceed after start finishes'
[ "$(cat "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE")" = "$$ $owner_ticks" ] || fail 'package hook did not keep PID and start ticks together'
[ -e "$FORKOP_PACKAGE_UPGRADE_STATE" ] || fail 'package hook did not capture running state after the action finished'
if ui service-action-begin-if-idle restart test >/dev/null 2>&1; then
    fail 'service action was allowed while package hook owns transition'
fi
sh "$0" --fake-apk-ancestor || fail 'package hook did not select the apk ancestor as transition owner'
ui package-upgrade-transition-active && fail 'dead transferred owner still blocked' || true
printf '%s %s\n' "$$" "$((owner_ticks + 1))" > "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE"
ui package-upgrade-transition-active && fail 'reused PID with changed start ticks still blocked' || true
state acquire-runtime-dir-lock-wait-until-package-upgrade "$work/reload.lock" "$$" 0 ||
    fail 'stale marker blocked the guarded runtime lock'
state release-runtime-dir-lock "$work/reload.lock"
job=$(ui service-action-begin-if-idle restart watchdog) || fail 'stale marker blocked guarded restart'
ui service-action-finish "$job" true done 0 >/dev/null || fail 'could not finish guarded restart fixture'
printf '%s %s\n' 999999 1 > "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE"
ui package-upgrade-transition-active && fail 'dead PID still blocked' || true
job=$(ui service-action-begin-if-idle restart watchdog) || fail 'dead marker blocked guarded restart'
ui service-action-finish "$job" true done 0 >/dev/null || fail 'could not finish dead-owner fixture'
echo 'PASS: package upgrade waits for active service action and blocks concurrent starts'

export FORKOP_RETIRED_FIXTURE="$work/retired"
export FORKOP_PACKAGE_TEST_ROOT="$FORKOP_RETIRED_FIXTURE"
mkdir -p "$FORKOP_RETIRED_FIXTURE/bin" "$FORKOP_RETIRED_FIXTURE/etc/rc.d" "$FORKOP_RETIRED_FIXTURE/tmp"
PATH="$FORKOP_RETIRED_FIXTURE/bin:$PATH"
export PATH
cat > "$FORKOP_RETIRED_FIXTURE/bin/ubus" <<'SH'
#!/bin/sh
set -eu
root="$FORKOP_RETIRED_FIXTURE"
json=$(printf '%s' "$4" | tr -d '[:space:]')
[ "$1:$2:$json" = 'call:service:{"name":"forkop-torrserver-direct"}' ] || exit 1
if [ "$3" = list ]; then
    [ ! -e "$root/ubus-unavailable" ] || exit 1
    if [ -e "$root/registered" ]; then
        printf '{"forkop-torrserver-direct":{"instances":{"instance1":{"pid":%s}}}}\n' "$(cat "$root/worker-pid")"
    else
        printf '{}\n'
    fi
elif [ "$3" = delete ]; then
    printf 'stop worker\n' >> "$root/actions"
    rm "$root/registered"
else
    exit 1
fi
SH
cat > "$FORKOP_RETIRED_FIXTURE/bin/nft" <<'SH'
#!/bin/sh
set -eu
root="$FORKOP_RETIRED_FIXTURE"
case "$*" in
    'list tables')
        [ -e "$root/empty-ruleset" ] || printf 'table inet ForkopTable\n'
        if [ -e "$root/legacy-table" ]; then
            printf 'table inet ForkopTorrServerDirect\n'
        fi
        ;;
    'delete table inet ForkopTorrServerDirect')
        [ ! -e "$root/nft-delete-fails" ] && [ ! -e "$root/registered" ] &&
            ! kill -0 "$(cat "$root/worker-pid")" 2>/dev/null || exit 1
        printf 'delete legacy table\n' >> "$root/actions"
        rm "$root/legacy-table"
        ;;
    *) exit 1 ;;
esac
SH
chmod +x "$FORKOP_RETIRED_FIXTURE/bin/ubus" "$FORKOP_RETIRED_FIXTURE/bin/nft"
rc_dir="$FORKOP_RETIRED_FIXTURE/etc/rc.d"
ruleset="$FORKOP_RETIRED_FIXTURE/tmp/forkop-torrserver-direct.nft"
ln -s ../init.d/forkop-torrserver-direct "$rc_dir/S100forkop-torrserver-direct"
ln -s /etc/init.d/forkop-torrserver-direct "$rc_dir/K9forkop-torrserver-direct"
ln -s ../init.d/torrserver "$rc_dir/S99torrserver"
ln -s ../init.d/unrelated "$rc_dir/S98forkop-torrserver-direct"
: > "$FORKOP_RETIRED_FIXTURE/registered"
: > "$FORKOP_RETIRED_FIXTURE/legacy-table"
: > "$ruleset"
: > "$FORKOP_RETIRED_FIXTURE/tmp/unrelated.nft"
sleep 2 &
worker=$!
printf '%s\n' "$worker" > "$FORKOP_RETIRED_FIXTURE/worker-pid"
pkg retire-torrserver-direct "$rc_dir" || fail 'legacy helper retirement failed'
wait "$worker"
printf 'stop worker\ndelete legacy table\n' | cmp -s - "$FORKOP_RETIRED_FIXTURE/actions" ||
    fail 'legacy table was removed before the old helper exited'
[ ! -L "$rc_dir/S100forkop-torrserver-direct" ] && [ ! -L "$rc_dir/K9forkop-torrserver-direct" ] ||
    fail 'legacy autostart links remained after update'
[ -L "$rc_dir/S99torrserver" ] && [ -L "$rc_dir/S98forkop-torrserver-direct" ] ||
    fail 'retirement touched an unrelated link'
[ ! -e "$ruleset" ] && [ -e "$FORKOP_RETIRED_FIXTURE/tmp/unrelated.nft" ] ||
    fail 'retirement did not remove only the legacy scratch rules'
pkg retire-torrserver-direct "$rc_dir" || fail 'legacy retirement is not idempotent'
[ "$(wc -l < "$FORKOP_RETIRED_FIXTURE/actions")" -eq 2 ] || fail 'retirement repeated a completed mutation'
: > "$FORKOP_RETIRED_FIXTURE/empty-ruleset"
pkg retire-torrserver-direct "$rc_dir" || fail 'retirement rejected a clean installation with no nftables tables'

: > "$FORKOP_RETIRED_FIXTURE/ubus-unavailable"
: > "$FORKOP_RETIRED_FIXTURE/legacy-table"
ln -s ../init.d/forkop-torrserver-direct "$rc_dir/S100forkop-torrserver-direct"
ln -s /etc/init.d/forkop-torrserver-direct "$rc_dir/K9forkop-torrserver-direct"
if pkg retire-torrserver-direct "$rc_dir"; then
    fail 'unavailable procd was treated as a stopped helper'
fi
[ -e "$FORKOP_RETIRED_FIXTURE/legacy-table" ] || fail 'retirement deleted a table without verifying the helper stopped'
[ -L "$rc_dir/S100forkop-torrserver-direct" ] && [ -L "$rc_dir/K9forkop-torrserver-direct" ] ||
    fail 'failed retirement removed legacy links needed on rollback'
echo 'PASS: package hook retires only the legacy TorrServer Direct worker, links, and table'

export FORKOP_CONFIG_PATH="$work/forkop.conf"
export FORKOP_UCI_STATE_FILE="$work/uci.state"
export FORKOP_BYTECODE_CACHE_DIR="$work/bytecode"
export FORKOP_COMPONENT_UPDATE_CHECK_CACHE_DIR="$work/component-cache"
export FORKOP_COMPONENT_UPDATE_CHECK_STATE_FILE="$work/component-state"
export FORKOP_INIT="$work/test-init"
printf 'config settings settings\n\toption torrserver_direct_enabled 1\n' > "$FORKOP_CONFIG_PATH"
printf 'forkop.settings=settings\nforkop.settings.torrserver_direct_enabled=1\n' > "$FORKOP_UCI_STATE_FILE"
cat > "$FORKOP_INIT" <<'SH'
#!/bin/sh
case "$1" in
    start) touch "$FORKOP_RETIRED_FIXTURE/main-started" ;;
    status) [ -e "$FORKOP_RETIRED_FIXTURE/main-started" ] ;;
    *) exit 1 ;;
esac
SH
chmod +x "$FORKOP_INIT"
touch "$FORKOP_PACKAGE_UPGRADE_STATE" "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE"
# Model package replacement having dropped the old init links after preinst saved them.
printf '%s\n' 'S100 ../init.d/forkop-torrserver-direct' 'K9 /etc/init.d/forkop-torrserver-direct' \
    > "$FORKOP_RETIRED_FIXTURE/tmp/forkop-legacy-torrserver-links"
rm "$rc_dir/S100forkop-torrserver-direct" "$rc_dir/K9forkop-torrserver-direct"
if pkg postinst > "$work/postinst.log" 2>&1; then
    fail 'postinst reported successful retirement with unavailable procd'
fi
grep -q 'Could not completely remove the legacy TorrServer Direct helper state' "$work/postinst.log" ||
    fail 'retirement failure was not reported by postinst'
[ -e "$FORKOP_RETIRED_FIXTURE/main-started" ] && [ ! -e "$FORKOP_PACKAGE_UPGRADE_STATE" ] &&
    [ ! -e "$FORKOP_PACKAGE_UPGRADE_QUIESCE_FILE" ] || fail 'retirement failure skipped restoring the main service'
[ "$(readlink "$rc_dir/S100forkop-torrserver-direct")" = ../init.d/forkop-torrserver-direct ] &&
    [ "$(readlink "$rc_dir/K9forkop-torrserver-direct")" = /etc/init.d/forkop-torrserver-direct ] ||
    fail 'failed postinst did not restore the exact boot links from preinst'
[ ! -e "$FORKOP_RETIRED_FIXTURE/tmp/forkop-legacy-torrserver-links" ] || fail 'rollback kept the temporary link snapshot'
rm "$FORKOP_RETIRED_FIXTURE/ubus-unavailable"
: > "$FORKOP_RETIRED_FIXTURE/nft-delete-fails"
if pkg postinst > "$work/retry.log" 2>&1; then
    fail 'pending postinst reported success while the legacy table could not be removed'
fi
grep -q 'Could not completely remove the legacy TorrServer Direct helper state' "$work/retry.log" ||
    fail 'retry did not report the nftables failure'
rollback_links="$FORKOP_RETIRED_FIXTURE/tmp/forkop-legacy-torrserver-links.rollback"
if [ ! -e /lib/apk/db/installed ]; then
    FORKOP_OPKG_ROLLBACK=1 pkg postinst || fail 'pending opkg configuration blocked rollback of other packages'
    legacy_init="$FORKOP_PACKAGE_TEST_ROOT/etc/forkop/upgrade-recovery/package-init"
    mkdir -p "$(dirname "$legacy_init")"
    cp "$FORKOP_INIT" "$legacy_init"
    FORKOP_INIT="$legacy_init" pkg postinst || fail 'older recovery journal could not finish pending opkg configuration'
    legacy_dir="$FORKOP_PACKAGE_TEST_ROOT/tmp/forkop-updates.fixture"
    mkdir "$legacy_dir"
    cp "$FORKOP_INIT" "$legacy_dir/package-init"
    old_app="$legacy_dir/rollback-luci-app-forkop_3.1.7.ipk"
    printf 'luci-app-forkop\t3.1.7\t%s\n' "$old_app" > "$legacy_dir/recovery-packages.tsv"
    cat > "$legacy_dir/mock-opkg" <<'SH'
#!/bin/sh
set -e
printf opkg > /proc/self/comm
ucode -L "$FORKOP_LIB" "$FORKOP_TEST_PACKAGE_UC" postinst
:
SH
    legacy_opkg() { FORKOP_INIT="$legacy_dir/package-init" sh "$legacy_dir/mock-opkg" "$@"; }
    legacy_opkg install --force-overwrite --force-reinstall --force-downgrade "$old_app" ||
        fail 'older LuCI could not restore its previous package'
    if legacy_opkg install --force-overwrite --force-reinstall --force-downgrade "$legacy_dir/rust-x-target.ipk" > "$work/forward.log" 2>&1 ||
        legacy_opkg configure forkop > "$work/configure.log" 2>&1; then
        fail 'older LuCI adapter deferred retirement outside rollback'
    fi
    grep -q 'Could not completely remove the legacy TorrServer Direct helper state' "$work/forward.log" &&
        grep -q 'Could not completely remove the legacy TorrServer Direct helper state' "$work/configure.log" ||
        fail 'ordinary legacy opkg calls did not report retirement failure'
    [ -e "$FORKOP_RETIRED_FIXTURE/legacy-table" ] && [ -L "$rc_dir/S100forkop-torrserver-direct" ] &&
        [ -L "$rc_dir/K9forkop-torrserver-direct" ] && [ -f "$rollback_links" ] ||
        fail 'opkg reconfigured the legacy helper or discarded its snapshot during rollback'
    cp "$rollback_links" "$work/rollback-links"
fi
rm "$FORKOP_RETIRED_FIXTURE/nft-delete-fails"
pkg postinst || fail 'postinst could not retry retirement on the same package'
[ ! -e "$FORKOP_RETIRED_FIXTURE/legacy-table" ] && grep -qx 'forkop.settings.torrserver_direct_enabled=1' "$FORKOP_UCI_STATE_FILE" ||
    fail 'postinst retry did not remove the legacy table or changed rollback settings'
[ ! -L "$rc_dir/S100forkop-torrserver-direct" ] && [ ! -L "$rc_dir/K9forkop-torrserver-direct" ] &&
    [ ! -e "$rollback_links" ] || fail 'postinst retry did not remove the legacy links and snapshot'
if [ -f "$work/rollback-links" ]; then
    cp "$work/rollback-links" "$rollback_links"
    pkg prerm upgrade || fail 'opkg could not prepare to replace the retried backend during rollback'
    [ "$(readlink "$rc_dir/S100forkop-torrserver-direct")" = ../init.d/forkop-torrserver-direct ] &&
        [ "$(readlink "$rc_dir/K9forkop-torrserver-direct")" = /etc/init.d/forkop-torrserver-direct ] &&
        [ ! -e "$rollback_links" ] || fail 'opkg rollback did not restore the links for the previous backend'
fi
echo 'PASS: postinst surfaces retirement failure after restoring Forkop and can retry'
