#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir "$work/packages" "$work/staged"
apk_version=6.12.94-r1
ipk_version=6.6.110-r1
apk_file="kmod-inet-diag-$apk_version.apk"
printf 'FriendlyWrt APK fixture\n' >"$work/packages/$apk_file"
apk_sha="$(sha256sum "$work/packages/$apk_file" | awk '{print $1}')"

# Use isolated feed paths and synthetic package bytes while keeping the URLs
# that the firmware actually supplies.
sed -e '/^main "\$@"$/d' \
    -e 's@file://usr/local/packages@LOCAL_FEED_URL@g' \
    -e "s@/usr/local/packages@$work/packages@g" \
    -e 's@LOCAL_FEED_URL@file://usr/local/packages@g' \
    -e "s@/etc/apk/repositories.d/local.list@$work/local.list@g" \
    -e "s@61d6f16ad0a12d71c7ecd87cf70ccae0764b0fa1198a6a53db7c77e957625c8a@$apk_sha@g" \
    "$ROOT/install.sh" >"$work/install-library.sh"
. "$work/install-library.sh"

TMP_DIR="$work/staged"
REPOSITORY_MODE=native-feeds
MIRROR_SUPPORTED=0
test_arch=aarch64_generic
test_target=rockchip/armv8
test_release=25.12.5
printf 'file://usr/local/packages/packages.adb\n' >"$work/local.list"

read_openwrt_release_value() {
    case "$1" in
        DISTRIB_ID) printf 'OpenWrt\n' ;;
        DISTRIB_ARCH) printf '%s\n' "$test_arch" ;;
        DISTRIB_RELEASE) printf '%s\n' "$test_release" ;;
        DISTRIB_TARGET) printf '%s\n' "$test_target" ;;
    esac
}
pkg_is_installed() { return 1; }
msg() { :; }
warn() { printf '%s\n' "$*" >&2; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pkg_install_name() { printf 'name %s\n' "$*" >>"$work/actions"; }
package_payload_size_kb() {
    [ "${1##*/}" = "$apk_file" ] || fail "unexpected package for size check: $1"
    cmp -s "$1" "$work/packages/$apk_file" || fail "size check did not use the verified APK"
    printf '43\n'
}
install_json_ucode() {
    [ "$1" = dependency-apk-size ] && [ "$trusted" = yes ] || return 1
    printf '46080\n'
}
apk() {
    if [ "$1 $2" = "--no-network query" ]; then
        return 0
    fi
    if [ "$1 $2" = "add --simulate" ]; then
        printf '%s\n' '(1/3) Installing kmod-inet-diag (6.12.94-r1)' \
            '(2/3) Installing forkop (3.4.1)' '(3/3) Installing luci-app-forkop (3.4.1)'
        return
    fi
    [ "$*" = "--no-network --repositories-file /dev/null add --allow-untrusted $TMP_DIR/$apk_file" ] ||
        fail "unexpected apk command: $*"
    cmp -s "$TMP_DIR/$apk_file" "$work/packages/$apk_file" || fail "APK contents changed before installation"
    printf 'file %s\n' "$apk_file" >>"$work/actions"
}
opkg_with_lock_retry() {
    if [ "$1 $2" = "install --noaction" ]; then
        printf '%s\n' 'Installing forkop (3.4.1) to root...' \
            'Installing kmod-inet-diag (6.6.110-r1) to root...' \
            'Installing luci-app-forkop (3.4.1) to root...'
        return
    fi
    fail "unexpected opkg command: $*"
}

run_preinstall() {
    printf '%s %s\n' "$1" "$2" >"$TMP_DIR/release-dependencies.list"
    : >"$work/actions"
    preinstall_release_dependencies
}

INSTALL_MODE=clean
FORKOP_BACKEND_FILE="$work/forkop.pkg"
FORKOP_APP_FILE="$work/luci-app-forkop.pkg"
check_plan() {
    list_release_dependencies >"$TMP_DIR/release-dependencies.list"
    [ "$(cat "$TMP_DIR/release-dependencies.list")" = "kmod-inet-diag $1" ] ||
        fail 'dry run did not select the expected dependency'
    [ "$(release_dependency_space_kb "$TMP_DIR/release-dependencies.list")" = "$2" ] ||
        fail 'wrong dependency size'
    : >"$work/actions"
    preinstall_release_dependencies
}
PKG_IS_APK=1
trusted=yes
check_plan "$apk_version" 45
[ "$(cat "$work/actions")" = 'name kmod-inet-diag' ] || fail 'trusted APK feed was bypassed'
trusted=no
printf 'kmod-inet-diag %s\n' "$apk_version" >"$work/plan"
for test_target in mediatek/filogic rockchip/armv8; do
    if [ "$test_target" = rockchip/armv8 ]; then test_release=25.12.4; fi
    if release_dependency_space_kb "$work/plan" >/dev/null 2>&1; then
        fail 'foreign target or release accepted'
    fi
done
test_release=25.12.5
check_plan "$apk_version" 43
[ "$(cat "$work/actions")" = "file $apk_file" ] || fail 'verified APK was not installed'
run_preinstall flock 2.40-r1
[ "$(cat "$work/actions")" = 'name flock' ] || fail 'unrelated dependency did not use native feeds'

printf 'tampered APK\n' >"$TMP_DIR/$apk_file"
if (run_preinstall kmod-inet-diag "$apk_version") 2>"$work/error"; then
    fail 'changed staged APK was accepted'
fi
[ ! -s "$work/actions" ] || fail 'changed APK reached the package manager'
printf 'tampered APK\n' >"$work/packages/$apk_file"
if release_dependency_space_kb "$work/plan" >/dev/null 2>&1; then
    fail 'changed source APK was accepted'
fi

PKG_IS_APK=0
test_release=24.10.4
mkdir "$work/lists"
opkg_lists_dir() { printf '%s\n' "$work/lists"; }
printf 'Package: kmod-inet-diag\nVersion: %s\nInstalled-Size: 51200\n' "$ipk_version" >"$work/lists/friendlywrt_packages"
check_plan "$ipk_version" 50
[ "$(cat "$work/actions")" = 'name kmod-inet-diag' ] || fail 'IPK did not use native feeds'
printf 'FriendlyWrt installer dependency checks passed\n'
