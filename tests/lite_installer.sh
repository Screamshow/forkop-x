#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
sed -e '/^main "\$@"$/d' -e "s@/usr/bin/forkop@$WORK/forkop@g" \
    "$ROOT/install.sh" > "$WORK/library.sh"
. "$WORK/library.sh"
export FORKOP_INSTALLER_CONFIG_DIR="$WORK/config" FORKOP_INSTALLER_INIT="$WORK/init"
export EVENTS="$WORK/events"
PKG_IS_APK=0
MIRROR_BASE_URL=https://mirror.example.test
VERSION=3.1.2
BASE=/forkop/lite/updates
PREFIX="$BASE/releases/$VERSION"
CORE_VERSION=0.0.53
CORE_ARCH=aarch64_cortex-a53
CORE_FILE="rust-x-lite_$CORE_VERSION-3_$CORE_ARCH.ipk"

make_package() {
    printf 'Package: %s\nVersion: %s\nArchitecture: all\n' "$1" "$VERSION" > "$WORK/control"
    tar -czf "$WORK/control.tar.gz" -C "$WORK" ./control
    tar -czf "$2" -C "$WORK" ./control.tar.gz
}

for package in forkop-lite luci-app-forkop-lite luci-i18n-forkop-lite-ru; do
    make_package "$package" "$WORK/${package}_$VERSION.ipk"
done

manifest() {
    printf '{"edition":"%s","tag_name":"%s","channel":"stable","xrust_version":"%s","xrust_revision":%s,"assets":[' \
        "${MANIFEST_EDITION:-lite}" "$VERSION" "$CORE_VERSION" "${PIN_REVISION:-3}"
    for package in forkop-lite luci-app-forkop-lite luci-i18n-forkop-lite-ru; do
        [ "$package" = forkop-lite ] || printf ','
        file="${package}_$VERSION.ipk"
        sha=$(sha256sum "$WORK/$file" | cut -d ' ' -f 1)
        printf '{"name":"%s","browser_download_url":"%s/%s","sha256":"%s"}' \
            "$file" "${ASSET_PREFIX:-$PREFIX}" "$file" "$sha"
    done
    printf ']}\n'
}

http_get() {
    printf '%s\n' "$1" >> "$EVENTS"
    case "$1" in
        "$MIRROR_BASE_URL$BASE/stable.json") manifest ;;
        "$MIRROR_BASE_URL/forkop/lite/rust-x/releases/$CORE_VERSION/manifest.json")
            printf '{"schema":1,"name":"rust-x-lite","version":"%s","minimum_forkop_major":3,"apk_signed":true,"package_revision":3,"assets":[{"package":"rust-x-lite","version":"%s-3","architecture":"%s","format":"ipk","name":"%s","url":"%s/%s","sha256":"%064d","size":1,"installed_size":1}]}' \
                "$CORE_VERSION" "$CORE_VERSION" "$CORE_ARCH" "$CORE_FILE" "${1%/*}" "$CORE_FILE" 0 ;;
        *) return 1 ;;
    esac
}

pkg_is_installed() { [ -n "${INSTALLED_PACKAGE:-}" ] && [ "$1" = "$INSTALLED_PACKAGE" ]; }
installed_forkop_package_version() {
    [ "$1" = forkop-lite ] && [ "${INSTALLED_PACKAGE:-}" = forkop-lite ] || return 1
    printf '3.1.1\n'
}
download_with_retry() {
    case "$1" in "$MIRROR_BASE_URL$PREFIX/"*) cp "$WORK/${1##*/}" "$2" ;; *) return 1 ;; esac
}
read_openwrt_release_value() { printf '%s\n' "${TARGET_ARCH:-$CORE_ARCH}"; }
temporary_available_space_kb() { printf '65536\n'; }
check_root() { :; }
acquire_installer_claim() { :; }
cleanup() { :; }
init_tmp_dir() { TMP_DIR=$(mktemp -d "$WORK/installer.XXXXXX"); }
detect_fetcher() { :; }
forkop_needs_xrust_repair() { return 1; }
sync_time() { :; }
check_system() { :; }
configure_package_mirror() { :; }
decide_i18n_installation() { :; }
select_sing_box_installation() { :; }
pkg_list_update() { :; }
ensure_bootstrap_ucode_runtime() { :; }
persist_release_channel() { printf 'channel %s\n' "$FORKOP_CHANNEL" >> "$EVENTS"; }
forkop_component_action_in_progress() { return 1; }

install_resolved_forkop_release() {
    [ "$INSTALL_MODE" = clean ] && [ "$FORKOP_RELEASE_TAG" = "$VERSION" ]
    prepare_core_package_plan
    set_xrust_package_identity
    [ "$core_package_version" = "$CORE_VERSION-3" ] && [ "$core_package_arch" = "$CORE_ARCH" ]
    download_forkop_packages
    printf 'clean %s %s %s %s\n' "$FORKOP_CORE_PACKAGE" "$FORKOP_BACKEND_NAME" \
        "$FORKOP_APP_NAME" "$FORKOP_I18N_NAME" >> "$EVENTS"
}

expect_failure() {
    reason=$1
    shift
    if ("$@") > "$WORK/error" 2>&1; then
        printf 'Expected installer failure: %s\n' "$reason" >&2
        exit 1
    fi
    grep -Fq "$reason" "$WORK/error"
}

for arch in aarch64_cortex-a53 x86_64 mipsel_24kc mips_24kc arm_cortex-a9_vfpv3-d16; do
    (CORE_ARCH=$arch; CORE_FILE="rust-x-lite_$CORE_VERSION-3_$CORE_ARCH.ipk"; main --edition lite)
done
grep -Fxq "clean rust-x-lite forkop-lite_$VERSION.ipk luci-app-forkop-lite_$VERSION.ipk luci-i18n-forkop-lite-ru_$VERSION.ipk" "$EVENTS"
PIN_REVISION=2 expect_failure 'Xrust is unavailable for this architecture' main --edition lite
ASSET_PREFIX="/forkop/updates/releases/$VERSION" expect_failure 'does not contain a forkop-lite' main --edition lite
MANIFEST_EDITION=full expect_failure 'does not contain a forkop-lite' main --edition lite
INSTALLED_PACKAGE=forkop expect_failure 'Remove the existing forkop installation' main --edition lite
INSTALLED_PACKAGE=forkop-lite expect_failure 'Remove the existing forkop-lite installation' main
TARGET_ARCH=mips_4kec expect_failure 'supports ARM64, x86_64, mipsel_24kc, mips_24kc and arm_cortex-a9_vfpv3-d16' main --edition lite

make_package forkop "$WORK/forkop-lite_$VERSION.ipk"
expect_failure 'forkop-lite archive does not match' main --edition lite

cat > "$WORK/forkop" <<'SH'
#!/bin/sh
printf 'backend %s\n' "$*" >> "$EVENTS"
SH
chmod +x "$WORK/forkop"
INSTALLED_PACKAGE=forkop-lite
(main --edition lite)
grep -Fxq "backend component_action forkop install_pinned_xrust $VERSION" "$EVENTS"
grep -Fxq 'channel stable' "$EVENTS"

echo 'PASS: Lite installation package identities, revision, release isolation and update delegation'
