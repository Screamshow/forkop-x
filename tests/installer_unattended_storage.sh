#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
sed '/^main "\$@"$/d' "$ROOT/install.sh" >"$work/library.sh"
. "$work/library.sh"
fail() { printf '%s\n' "$*" >&2; exit 1; }
msg() { :; }
warn() { :; }
TMP_DIR="$work"
sing_box_is_present() { return 1; }
select_sing_box_installation
[ "$SING_BOX_INSTALL_VARIANT" = rust-x ] || fail 'fresh install did not select Xrust'
sing_box_is_present() { return 0; }
select_sing_box_installation
[ -z "$SING_BOX_INSTALL_VARIANT" ] || fail 'installed variant changed'
FORKOP_LEGACY_DETECTED=1
prepare_legacy_config_backup() { touch "$work/backup"; }
confirm_legacy_migration </dev/null
[ -f "$work/backup" ] || fail 'automatic legacy migration omitted backup'

mkdir -p "$work/data" "$work/package"
dd if=/dev/zero of="$work/data/core" bs=1024 count=10 2>/dev/null
tar -czf "$work/package/data.tar.gz" -C "$work/data" .
tar -czf "$work/target.ipk" -C "$work/package" .
dd if=/dev/zero of="$work/data/core" bs=1024 count=20 2>/dev/null
tar -czf "$work/package/data.tar.gz" -C "$work/data" .
tar -czf "$work/rollback.ipk" -C "$work/package" .
PKG_IS_APK=0
FORKOP_BACKEND_FILE="$work/target.ipk"
FORKOP_APP_FILE=""
FORKOP_I18N_FILE=""
UPDATE_ROLLBACK_MANIFEST="$work/rollback.tsv"
printf 'forkop\t1\t%s\n' "$work/rollback.ipk" >"$UPDATE_ROLLBACK_MANIFEST"
CORE_PACKAGE_SPACE_KB=0
opkg_with_lock_retry() { echo 'Installing forkop (2) to root...'; }
[ "$(forkop_install_required_space_kb)" = 276 ] || fail 'rollback counted twice or payload underestimated'
available_flash_space_kb() { echo "$flash"; }
df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\ntest 99999 0 %s 0%% /tmp\n' "$memory"; }
flash=276; memory=8192
ensure_flash_space </dev/null
flash=275
if (ensure_flash_space </dev/null) >/dev/null 2>&1; then fail 'flash shortage accepted'; fi
flash=276; memory=8191
if (ensure_flash_space </dev/null) >/dev/null 2>&1; then fail 'RAM shortage accepted'; fi

# Simulate nested/shared packages, a package already installed, and a core
# whose payload is part of CORE_PACKAGE_SPACE_KB. Only the two new packages
# add space, rounded up separately (2 + 3 KiB).
XRUST_PACKAGE_FILE="$work/rust-x.pkg"
CORE_PACKAGE_SPACE_KB=15
FORKOP_APP_FILE="$work/app.pkg"
FORKOP_BACKEND_FILE="$work/backend.pkg"
package_payload_size_kb() {
    case "$1" in
        "$FORKOP_BACKEND_FILE") echo 10 ;;
        "$FORKOP_APP_FILE") echo 3 ;;
        "$work/rollback.ipk") echo 20 ;;
        *) return 1 ;;
    esac
}
pkg_is_installed() { [ "$1" = already-installed ]; }
pkg_install_name() { echo "$1" >>"$work/installs"; }
simulate() {
    echo simulated >>"$work/runs"
    counter=0
    for package in bind-libs bind-dig bind-libs already-installed forkop luci-app-forkop rust-x; do
        counter=$((counter + 1))
        if [ "$PKG_IS_APK" = 1 ]; then
            printf '(%2d/7) Installing %s (1.0-r1)\n' "$counter" "$package"
        else
            printf 'Installing %s (1.0-r1) to root...\n' "$package"
        fi
    done
}
dependency_size() {
    case "$1" in
        bind-libs) echo 1025 ;;
        bind-dig) echo 3072 ;;
        *) return 1 ;;
    esac
}
apk() {
    case "$1 $2" in
        'add --simulate') simulate ;;
        '--no-network query')
            [ "$8" = name,version,installed-size ] || return 1
            size="$(dependency_size "$9")" || return 1
            printf '[{"name":"%s","version":"old","installed-size":99999},{"name":"%s","version":"1.0-r1","installed-size":1},{"name":"%s","version":"1.0-r1","installed-size":%s}]\n' "$9" "$9" "$9" "$size"
            ;;
        *) return 1 ;;
    esac
}
opkg_with_lock_retry() {
    [ "$1 $2" = 'install --noaction' ] && simulate
}
opkg_lists_dir() { echo "$work/lists"; }
mkdir "$work/lists"
printf 'Package: bind-libs\nVersion: old\nInstalled-Size: 99999\n\nPackage: bind-libs\nVersion: 1.0-r1\nInstalled-Size: 1025\nSize: 35\n' >"$work/lists/base"
printf 'Package: bind-dig\nVersion: 1.0-r1\nInstalled-Size: 3072\nSize: 36\n' | gzip >"$work/lists/packages"
memory=8192
for PKG_IS_APK in 0 1; do
    for INSTALL_MODE in clean update; do
        if [ "$INSTALL_MODE" = update ]; then
            UPDATE_ROLLBACK_MANIFEST="$work/rollback.tsv"
            required=296
        else
            UPDATE_ROLLBACK_MANIFEST=""
            required=289
        fi
        : >"$work/installs"
        flash=$((required - 1))
        if (ensure_flash_space </dev/null) >/dev/null 2>&1; then fail 'dependency shortage accepted'; fi
        [ ! -s "$work/installs" ] || fail 'preflight installed a package'
        : >"$work/runs"
        flash=$required
        ensure_flash_space </dev/null
        preinstall_release_dependencies
        [ "$(cat "$work/runs")" = simulated ] || fail 'dependency resolution repeated'
        [ "$(cat "$work/installs")" = "$(printf 'bind-dig\nbind-libs')" ] || fail 'dependency installed twice or missed'
    done
done
INSTALL_MODE=clean
flash=9999
for PKG_IS_APK in 0 1; do
    for bad in empty missing malformed conflict truncated; do
        (
            simulate() {
                case "$bad" in
                    empty) return 0 ;;
                    missing) echo 'OK: 0 MiB in 0 packages'; return 0 ;;
                esac
                printf '(1/3) Installing forkop (1)\n(2/3) Installing luci-app-forkop (1)\n'
                [ "$bad" = truncated ] && return 0
                printf '(3/3) Installing rust-x (1)\n'
                case "$bad" in
                    malformed) echo 'Installing unknown (' ;;
                    conflict) echo 'Installing forkop (2)' ;;
                esac
            }
            if (ensure_flash_space </dev/null) >/dev/null 2>&1; then fail "accepted $bad simulation"; fi
        )
    done
done
dependency_size() { return 1; }
rm -f "$work/lists/packages"
for PKG_IS_APK in 0 1; do
    if (ensure_flash_space </dev/null) >/dev/null 2>&1; then fail 'missing size treated as zero'; fi
done
simulate() { echo 'conflict'; return 1; }
for PKG_IS_APK in 0 1; do
    INSTALL_MODE=clean
    if (ensure_flash_space </dev/null) >/dev/null 2>&1; then fail 'fresh install with failed simulation accepted'; fi
    INSTALL_MODE=update
    ensure_flash_space </dev/null
done
echo 'Unattended installer, payload, rollback and storage boundaries: OK'
