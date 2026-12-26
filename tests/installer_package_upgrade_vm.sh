#!/bin/sh
# Use the existing OpenWrt 24/25 VMs. Stage install.sh and the three Full
# packages (forkop, LuCI, Russian i18n) for each release in original/ and target/.
# The original archives must match the installed release, including build content.
# FORKOP_TEST_VM=1 sh tests/installer_package_upgrade_vm.sh STAGE TARGET_VERSION ORIGINAL_VERSION [installer|component|all]
# FORKOP_TEST_ACTION_UC may point to a staged updater using the installed libraries.
set -eu
umask 077
[ "${FORKOP_TEST_VM:-}" = 1 ] || { echo 'Set FORKOP_TEST_VM=1 on a test VM' >&2; exit 1; }
ubus call system board | grep -qi VMware || { echo 'VMware VM required' >&2; exit 1; }
ROOT=$(cd "${1:?staged directory required}" && pwd)
TARGET=${2:?target Full release required}
ORIGINAL=${3:?installed Full release required}
MODE=${4:-all}
case "$MODE" in installer|component|all) ;; *) exit 2 ;; esac
for version in "$ORIGINAL" "$TARGET"; do
    printf '%s\n' "$version" | grep -Eq '^3\.[0-9]+\.[0-9]+(-canary\.[0-9]+)?$'
done
[ "$ORIGINAL" != "$TARGET" ]
LIB=/usr/lib/forkop
SERVICE=/etc/init.d/forkop
if command -v apk >/dev/null 2>&1; then
    PKG_IS_APK=1
    EXT=apk
else
    PKG_IS_APK=0
    EXT=ipk
fi
NAMES='forkop luci-app-forkop luci-i18n-forkop-ru'
for name in $NAMES; do
    test -s "$ROOT/original/${name}_$ORIGINAL.$EXT"
    test -s "$ROOT/target/${name}_$TARGET.$EXT"
done
test -s "$ROOT/install.sh"
WORK=$(mktemp -d "$ROOT/upgrade-results.XXXXXX")
echo "Package test evidence: $WORK"
TMP_DIR="$WORK/adapter"
mkdir -p "$TMP_DIR"
sed -n '/^prepare_package_init_adapter() {/,/^}/p; /^pkg_install_files() {/,/^}/p' "$ROOT/install.sh" > "$WORK/functions.sh"
sed -n '/^opkg_with_lock_retry() (/,/^)/p' "$ROOT/install.sh" >> "$WORK/functions.sh"
sed -n '/^install_json_helper_path() {/,/^install_json_ucode() {/p' "$ROOT/install.sh" | sed '$d' >> "$WORK/functions.sh"
. "$WORK/functions.sh"
prepare_package_init_adapter

package_version() {
    ucode -L "$LIB" "$LIB/core/packages.uc" version "$1"
}

check_versions() {
    expected=$1
    if [ "$EXT" = apk ]; then
        expected=$(printf '%s\n' "$expected" | sed 's/-canary\./_rc/')
    fi
    for name in $NAMES; do
        actual=$(package_version "$name")
        [ "$actual" = "$expected" ] || {
            printf '%s\n' "$name $actual does not match $expected" >&2
            return 1
        }
    done
}

package_list() {
    if [ "$EXT" = apk ]; then
        apk list --installed --manifest > "$WORK/unsorted-packages"
    else
        opkg list-installed > "$WORK/unsorted-packages"
    fi
    sort "$WORK/unsorted-packages"
}

wait_idle() {
    remaining=120
    until ucode -L "$LIB" "$LIB/service/ui.uc" service-action-idle; do
        [ "$remaining" -gt 0 ] || return 1
        remaining=$((remaining - 1))
        sleep 1
    done
}

service_state() {
    if "$SERVICE" status >/dev/null 2>&1; then echo running; else echo stopped; fi
    if "$SERVICE" enabled; then echo enabled; else echo disabled; fi
}

check_health() {
    wait_for_idle_runtime "$LIB"
    test ! -e /var/run/forkop/reload.pending
    test ! -d /var/run/forkop.reload.lock
    service_state > "$WORK/service.after"
    cmp "$WORK/service.before" "$WORK/service.after"
    if [ "$WAS_RUNNING" = 1 ]; then
        /etc/init.d/forkop-xrust running
        [ "$(ucode -L "$LIB" "$LIB/service/state.uc" sing-box-process-count)" = 1 ]
        nslookup localhost 127.0.0.1 > "$WORK/dns.after"
    else
        [ "$(ucode -L "$LIB" "$LIB/service/state.uc" sing-box-process-count)" = 0 ]
    fi
}

normalize_config() {
    sed '/^[[:space:]]*option shutdown_correctly[[:space:]]/d' "$1"
}

check_config() {
    normalize_config /etc/config/forkop > "$WORK/config.actual"
    if ! cmp "$WORK/config.expected" "$WORK/config.actual"; then
        cp "$WORK/config.actual" "$WORK/config.mismatch"
        return 1
    fi
}

install_original() {
    set --
    for name in $NAMES; do
        set -- "$@" "$ROOT/original/${name}_$ORIGINAL.$EXT"
    done
    if [ "$EXT" = apk ]; then
        apk --preserve-env add --no-network --allow-untrusted --force-reinstall "$@"
    else
        opkg install --force-overwrite --force-downgrade --force-reinstall "$@"
    fi
}

restore_saved_files() {
    for path in $SAVED_FILES; do
        saved="$WORK/saved$path"
        if [ -f "$saved" ]; then
            cp -p "$saved" "$path"
        else
            rm -f "$path"
        fi
    done
    if [ -n "$BACKUP_MODE" ]; then
        chmod "$BACKUP_MODE" /etc/forkop-backups
    elif [ -d /etc/forkop-backups ]; then
        rmdir /etc/forkop-backups
    fi
}

restore() {
    status=$?
    trap - EXIT INT TERM
    if [ -n "${HTTP_PID:-}" ]; then
        kill "$HTTP_PID" 2>/dev/null || true
        wait "$HTTP_PID" 2>/dev/null || true
    fi
    [ "$MUTATED" = 1 ] || exit "$status"
    if [ -e /etc/rc.d/S98forkop-upgrade-recovery ] || [ -L /etc/rc.d/S98forkop-upgrade-recovery ]; then
        echo "Upgrade recovery is pending. Preserving its journal and test evidence in $WORK" >&2
        exit 1
    fi
    wait_idle
    "$SERVICE" stop
    if ! check_versions "$ORIGINAL" > /dev/null 2>&1; then
        install_original
    fi
    restore_saved_files
    if [ "$WAS_ENABLED" = 1 ]; then "$SERVICE" enable; else "$SERVICE" disable; fi
    if [ "$WAS_RUNNING" = 1 ]; then "$SERVICE" start; fi
    wait_idle
    # Lifecycle code can update shutdown_correctly during start and stop.
    check_config
    restore_saved_files
    check_versions "$ORIGINAL"
    check_health
    package_list > "$WORK/packages.after"
    cmp "$WORK/packages.before" "$WORK/packages.after"
    if [ "$EXT" = apk ]; then
        cmp "$WORK/world.before" /etc/apk/world
    fi
    sha256sum -c "$WORK/core.before"
    cmp "$WORK/saved/etc/config/forkop" /etc/config/forkop
    echo "Original packages, configuration and service state restored"
    exit "$status"
}

test -z "$(uci changes)" || { echo 'Pending UCI changes, refusing package test' >&2; exit 1; }
. "$(dirname "$0")/helpers/runtime_idle.sh"
wait_for_idle_runtime "$LIB"
test ! -e /var/run/forkop/reload.pending
wait_idle
check_versions "$ORIGINAL"
test ! -e /etc/rc.d/S98forkop-upgrade-recovery
test ! -L /etc/rc.d/S98forkop-upgrade-recovery
package_list > "$WORK/packages.before"
ubus call service list > "$WORK/services.before"
service_state > "$WORK/service.before"
if [ "$EXT" = apk ]; then
    cp -p /etc/apk/world "$WORK/world.before"
fi
WAS_RUNNING=0
WAS_ENABLED=0
if grep -qx running "$WORK/service.before"; then WAS_RUNNING=1; fi
if grep -qx enabled "$WORK/service.before"; then WAS_ENABLED=1; fi
SAVED_FILES='/etc/config/forkop /etc/config/forkop.apk-new /etc/config/forkop-opkg /etc/forkop-backups/configuration.tar.gz'
BACKUP_MODE=
if [ -d /etc/forkop-backups ]; then
    BACKUP_MODE=$(ucode -e 'print(sprintf("%o", require("fs").stat("/etc/forkop-backups").mode & 0777));')
    for path in /etc/forkop-backups/before-*.tar.gz; do
        if [ -f "$path" ]; then SAVED_FILES="$SAVED_FILES $path"; fi
    done
fi
for path in $SAVED_FILES; do
    if [ -f "$path" ]; then
        mkdir -p "$WORK/saved$(dirname "$path")"
        cp -p "$path" "$WORK/saved$path"
    fi
done
sha256sum /usr/bin/xrust > "$WORK/core.before"
normalize_config /etc/config/forkop > "$WORK/config.expected"
check_health

MUTATED=0
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [ "$MODE" != installer ]; then
    # Exercise the same component-action entry used by the LuCI updater.
    # A local release feed declares the already installed Full core pin.
    port=${FORKOP_TEST_UPGRADE_PORT:-18196}
    mirror="http://127.0.0.1:$port"
    core_name=
    for name in rust-x xrust; do
        if core_candidate=$(package_version "$name" 2>/dev/null) && [ -n "$core_candidate" ]; then
            [ -z "$core_name" ]
            core_name=$name
            core_version=$core_candidate
        fi
    done
    test -n "$core_name"
    core_build=${core_version%-*}
    core_rev=${core_version##*-}
    core_rev=${core_rev#r}
    printf '%s\n' "$core_build" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'
    printf '%s\n' "$core_rev" | grep -Eq '^[1-9][0-9]*$'
    arch=$(sed -n "s/^DISTRIB_ARCH=['\"]\{0,1\}\([A-Za-z0-9_-]*\)['\"]\{0,1\}$/\1/p" /etc/openwrt_release)
    test -n "$arch"
    mkdir -p "$WORK/www/forkop/rust-x/releases/$core_build" "$WORK/www/forkop/updates" "$WORK/bin"
    core_filename="${core_name}_${core_version}_${arch}.$EXT"
    core_dir="/forkop/rust-x/releases/$core_build"
    # The code resolves the manifest but skips staging when name and revision
    # already match. Do not serve an archive for a core change in this test.
    fixture_digest=$(cut -d ' ' -f1 "$WORK/core.before")
    printf '{"schema":1,"name":"%s","version":"%s","package_revision":%s,"minimum_forkop_major":3,"assets":[{"package":"%s","name":"%s","version":"%s","architecture":"%s","format":"%s","sha256":"%s","size":1,"url":"%s"}]}\n' \
        "$core_name" "$core_build" "$core_rev" "$core_name" "$core_filename" "$core_version" "$arch" "$EXT" "$fixture_digest" "$mirror$core_dir/$core_filename" \
        > "$WORK/www$core_dir/manifest.json"

    make_release() {
        version=$1
        path=/forkop/updates/releases/$version
        case "$version" in *-canary.*) path=/forkop/updates/canary/releases/$version ;; esac
        mkdir -p "$WORK/www$path"
        printf '{"tag_name":"%s","html_url":"%s","xrust_version":"%s","xrust_revision":%s,"assets":[' "$version" "$path/" "$core_build" "$core_rev"
        separator=
        for name in $NAMES; do
            file="${name}_$version.$EXT"
            cp "$ROOT/$2/$file" "$WORK/www$path/$file"
            digest=$(sha256sum "$WORK/www$path/$file")
            printf '%s{"name":"%s","sha256":"%s","browser_download_url":"%s"}' "$separator" "$file" "${digest%% *}" "$path/$file"
            separator=,
        done
        printf ']}'
    }

    make_release "$ORIGINAL" original > "$WORK/original.json"
    make_release "$TARGET" target > "$WORK/target.json"
    {
        printf '{"format":1,"releases":['
        cat "$WORK/original.json"
        printf ','
        cat "$WORK/target.json"
        printf ']}\n'
    } > "$WORK/www/forkop/updates/releases.json"
    # uhttpd requires world-readable payloads. The enclosing work tree stays private.
    find "$WORK/www" -type f -exec chmod 644 {} +
    uhttpd -f -p "127.0.0.1:$port" -h "$WORK/www" > "$WORK/http.log" 2>&1 &
    HTTP_PID=$!
    attempts=10
    until curl -fsS --noproxy '*' "$mirror/forkop/updates/releases.json" > /dev/null; do
        kill -0 "$HTTP_PID"
        [ "$attempts" -gt 0 ]
        attempts=$((attempts - 1))
        sleep 1
    done

    if [ "$EXT" = apk ]; then manager=apk; else manager=opkg; fi
    FORKOP_TEST_REAL_MANAGER=$(command -v "$manager")
    FORKOP_TEST_TARGET_ARCHIVE="forkop_$TARGET.$EXT"
    export FORKOP_TEST_REAL_MANAGER FORKOP_TEST_TARGET_ARCHIVE WORK
    cat > "$WORK/bin/$manager" <<'SH'
#!/bin/sh
set -eu
[ "${1:-}" != update ] || exit 0
install=0
simulate=0
target=0
rollback=0
for arg do
    case "$arg" in
        install|add) install=1 ;;
        --simulate|--noaction) simulate=1 ;;
        */"$FORKOP_TEST_TARGET_ARCHIVE") target=1 ;;
        */rollback-forkop_*.ipk|*/rollback-forkop_*.apk) rollback=1 ;;
    esac
done
# The loopback fixture serves release assets only. Real package scripts
# must keep the original repository configuration and mirror URL.
unset FORKOP_MIRROR_BASE_URL
case "$FORKOP_TEST_REAL_MANAGER" in
    */apk) "$FORKOP_TEST_REAL_MANAGER" --no-network "$@" ;;
    *) "$FORKOP_TEST_REAL_MANAGER" "$@" ;;
esac
if [ "$install$simulate$rollback" = 101 ]; then
    # Do not interrupt recovery if prerm incorrectly disarmed the journal.
    # Record the observation and assert it once the updater has finished.
    if [ -x /etc/rc.d/S98forkop-upgrade-recovery ]; then
        touch "$WORK/rollback-armed"
    fi
fi
if [ "${FORKOP_TEST_INJECT_FAILURE:-0}" = 1 ] && [ "$install$simulate$target" = 101 ]; then
    uci set forkop.settings.vm_upgrade_probe=injected
    uci commit forkop
    touch "$WORK/injected"
    exit 42
fi
if [ "${FORKOP_TEST_INJECT_FAILURE:-0}" = startup ] && [ "$install$simulate$target" = 101 ]; then
    # Return installation success, then let Xrust reject the synthetic outbound.
    uci set forkop.vm_upgrade_reject=section
    uci set forkop.vm_upgrade_reject.enabled=1
    uci set forkop.vm_upgrade_reject.action=connection
    uci add_list 'forkop.vm_upgrade_reject.outbound_jsons={"type":"vmess","tag":"vm-reject","server":"127.0.0.1","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001","security":"auto"}'
    uci commit forkop
    touch "$WORK/startup-injected"
fi
SH
    chmod 700 "$WORK/bin/$manager"

    component_update() {
        local injection=$1
        if [ -n "${FORKOP_TEST_ACTION_UC:-}" ]; then
            set -- ucode -L /usr/lib/forkop "$FORKOP_TEST_ACTION_UC" component-action forkop install "$TARGET"
        else
            set -- /usr/bin/forkop component_action forkop install "$TARGET"
        fi
        PATH="$WORK/bin:$PATH" no_proxy=127.0.0.1 NO_PROXY=127.0.0.1 \
            FORKOP_TEST_INJECT_FAILURE="$injection" FORKOP_MIRROR_BASE_URL="$mirror" "$@"
    }

    MUTATED=1
    if component_update 1 > "$WORK/component-failure.log" 2>&1; then
        echo 'Component update accepted failure after package installation' >&2
        exit 1
    fi
    test -f "$WORK/injected"
    grep -q 'previous configuration, packages and service restored' "$WORK/component-failure.log"
    check_rollback_journal() {
        test -f "$WORK/rollback-armed" || {
            echo 'Recovery was not armed after restoring the previous backend' >&2
            return 1
        }
        rm "$WORK/rollback-armed"
        test ! -L /etc/rc.d/S98forkop-upgrade-recovery
        test ! -e /etc/rc.d/S98forkop-upgrade-recovery
        test ! -e /etc/forkop/upgrade-recovery
    }
    check_rollback_journal
    check_versions "$ORIGINAL"
    check_config
    check_health
    sha256sum -c "$WORK/core.before"
    echo "PASS: component update rolled back a failure after the native package installation ($EXT)"

    if [ "$WAS_RUNNING" = 1 ]; then
        test -z "$(uci -q get forkop.vm_upgrade_reject || true)"
        if component_update startup > "$WORK/startup-failure.log" 2>&1; then
            echo 'Component update accepted a rejected Xrust configuration' >&2
            exit 1
        fi
        test -f "$WORK/startup-injected"
        grep -Fq 'Forkop did not recover after installing release packages' "$WORK/startup-failure.log"
        grep -Fq 'previous configuration, packages and service restored' "$WORK/startup-failure.log"
        check_rollback_journal
        check_versions "$ORIGINAL"
        check_config
        check_health
        sha256sum -c "$WORK/core.before"
        echo "PASS: failed startup rolled back packages, Xrust, UCI and DNS ($EXT)"
        ucode -L "$LIB" "$LIB/service/state.uc" mark-pending-reload /var/run/forkop/reload.pending vm-upgrade
        test -e /var/run/forkop/reload.pending
    fi
    component_update 0 > "$WORK/component-success.log" 2>&1
    check_versions "$TARGET"
    check_config
    check_health
    sha256sum -c "$WORK/core.before"
    echo "PASS: component update keeps configuration, original Xrust and service state ($EXT)"
fi

if [ "$MODE" != component ]; then
    MUTATED=1
    "$FORKOP_INIT" stop
    if [ "$MODE" = all ]; then
        install_original
        restore_saved_files
    fi
    for run in 1 2; do
        if [ "$EXT" = apk ]; then
            set --
            for name in $NAMES; do
                set -- "$@" "$ROOT/target/${name}_$TARGET.$EXT"
            done
            pkg_install_files "$@"
        else
            for name in luci-app-forkop luci-i18n-forkop-ru forkop; do
                pkg_install_files "$ROOT/target/${name}_$TARGET.$EXT"
            done
        fi
        check_versions "$TARGET"
        check_config
        sha256sum -c "$WORK/core.before"
        echo "PASS: installer package upgrade/repeat $run ($EXT), configuration preserved"
    done
fi
