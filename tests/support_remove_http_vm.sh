#!/bin/sh
# Mutates only the named test VM: remove a disposable system tailscale package over the LuCI API.
# Run after capturing package/service state, with the main client stopped/disabled.
set -eu
umask 077
# The caller provisions and cleans up the package on a disposable VM.
[ "${FORKOP_TEST_DISPOSABLE_TAILSCALE:-}" = 1 ] || {
    echo 'Require FORKOP_TEST_DISPOSABLE_TAILSCALE=1 for the temporary package' >&2
    exit 1
}
[ "${FORKOP_TEST_VM:-}" = 1 ] && ubus call system board | grep -qi VMware || exit 1
[ ! -e /usr/lib/forkop-support ] || exit 1
if command -v apk >/dev/null; then
    installed() { apk info -e tailscale >/dev/null 2>&1; }
    packages() { apk list --installed | sed 's/^tailscale-\([0-9]\)/tailscale \1/' | sort; }
else
    installed() { opkg status tailscale | grep -q '^Status: .* installed$'; }
    packages() { opkg list-installed | sort; }
fi
if /etc/init.d/tailscale enabled || pgrep -x tailscaled >/dev/null 2>&1; then
    echo 'refusing test with an enabled or running main Tailscale client'; exit 1
fi
installed
test_dir=$(mktemp -d /tmp/forkop-support-remove-test.XXXXXX)
packages > "$test_dir/packages.before"
sid=$(ubus call session create '{"timeout":180}' | jsonfilter -e '@.ubus_rpc_session')
token=$(cat /proc/sys/kernel/random/uuid)
cleanup() {
    ubus call session destroy "{\"ubus_rpc_session\":\"$sid\"}" >/dev/null
    if [ -x /etc/init.d/tailscale ]; then /etc/init.d/tailscale disable >/dev/null 2>&1 || true; fi
    rm -rf "$test_dir"
}
trap cleanup EXIT
ubus call session set "{\"ubus_rpc_session\":\"$sid\",\"values\":{\"username\":\"root\",\"token\":\"$token\"}}" >/dev/null
ubus call session grant "{\"ubus_rpc_session\":\"$sid\",\"scope\":\"access-group\",\"objects\":[[\"luci-app-forkop\",\"read\"],[\"luci-app-forkop\",\"write\"],[\"luci-base\",\"read\"],[\"luci-base\",\"write\"]]}" >/dev/null
url=http://127.0.0.1/cgi-bin/luci/admin/services/forkop/remote-support
request() {
    curl -s -o "$test_dir/body" -w '%{http_code}' -b "sysauth_http=$sid" -d "$1&token=$token" "$url"
}
wait_idle() {
    count=0
    while :; do
        [ "$(request operation=status)" = 200 ]
        active=$(jsonfilter -i "$test_dir/body" -e '@.data.active')
        [ "$active" = true ] || break
        count=$((count + 1)); [ "$count" -lt 90 ]
        sleep 1
    done
    [ "$(jsonfilter -i "$test_dir/body" -e '@.data.phase')" = stopped ]
}
[ "$(request operation=remove)" = 400 ]
echo 'removal without explicit consent rejected'
/etc/init.d/tailscale enable
[ "$(request operation=status)" = 200 ]
[ "$(jsonfilter -i "$test_dir/body" -e '@.data.removable')" = false ]
[ "$(request 'operation=remove&consent=remove-tailscale-package')" = 400 ]
[ "$(request 'operation=remove&consent=remove-system-tailscale')" = 400 ]
/etc/init.d/tailscale disable
echo 'enabled main client removal rejected'
[ "$(request operation=status)" = 200 ]
[ "$(jsonfilter -i "$test_dir/body" -e '@.data.package_installed')" = true ]
[ "$(jsonfilter -i "$test_dir/body" -e '@.data.removable')" = true ]
[ "$(request 'operation=remove&consent=remove-tailscale-lite')" = 400 ]
[ "$(request 'operation=remove&consent=remove-system-tailscale')" = 200 ]
sleep 1
wait_idle
if installed; then echo 'package still installed'; exit 1; fi
packages > "$test_dir/packages.removed"
awk '$1 != "tailscale"' "$test_dir/packages.before" > "$test_dir/packages.expected"
cmp "$test_dir/packages.expected" "$test_dir/packages.removed"
[ "$(request operation=status)" = 200 ]
[ "$(jsonfilter -i "$test_dir/body" -e '@.data.package_installed')" = false ]
[ "$(jsonfilter -i "$test_dir/body" -e '@.data.lite_installed')" = false ]
[ "$(jsonfilter -i "$test_dir/body" -e '@.data.removable')" = false ]
# The install action provisions the isolated support client. It cannot
# reinstall an OpenWrt package. Its lifecycle is covered in support_lite_vm.
echo 'HTTP system package removal passed; other packages preserved'
