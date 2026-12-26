#!/bin/sh
set -eu
installer=${1:-"$(dirname "$0")/../install.sh"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

sed -e '/^main "\$@"$/d' \
    -e "s@/usr/bin/xrust@$work/xrust@g" \
    -e "s@/usr/lib/rust-x/sing-box@$work/legacy-xrust@g" \
    "$installer" > "$work/library.sh"

exercise() (
    . "$work/library.sh"
    fail() { printf '%s\n' "$1" >&2; exit 1; }
    check_root() { :; }
    acquire_installer_claim() { :; }
    init_tmp_dir() { :; }
    detect_fetcher() { :; }
    forkop_needs_xrust_repair() { return 1; }
    sync_time() { :; }
    check_system() { :; }
    read_openwrt_release_value() { echo aarch64_cortex-a53; }
    configure_package_mirror() { :; }
    detect_legacy_installation() { :; }
    detect_install_mode() { INSTALL_MODE=$fixture_mode; }
    check_tailscale_upgrade() { :; }
    decide_i18n_installation() { :; }
    pkg_list_update() { :; }
    ensure_bootstrap_ucode_runtime() { :; }
    resolve_forkop_release() {
        [ "$FORKOP_EDITION" = full ] && [ "$FORKOP_CHANNEL" = "$channel" ] || fail "wrong release channel"
        case "$FORKOP_CHANNEL" in
            stable) FORKOP_RELEASE_TAG=3.1.7 ;;
            canary) FORKOP_RELEASE_TAG=3.1.8-canary.1 ;;
        esac
        FORKOP_RELEASE_JSON='{}'
    }
    pkg_is_installed() { [ "$1" = "${fixture_package:-}" ]; }
    command_exists() { return 1; }
    installed_forkop_package_version() { echo 2.7.2; }
    install_json_ucode() {
        case "$1" in
            release-xrust-version) echo 0.0.59 ;;
            release-before-bridge) echo 1 ;;
            *) fail "Unexpected installer operation $1" ;;
        esac
    }
    cleanup() { :; }
    download_forkop_packages() { echo 'downloading Forkop packages'; }
    prepare_core_package_plan() {
        FORKOP_CORE_PACKAGE=${fixture_catalog:-rust-x}
        if [ "${fixture_race:-}" = yes ]; then
            printf 'new file\n' > "$work/xrust"
        fi
    }
    stage_fresh_pinned_xrust() { echo "staging $FORKOP_CORE_PACKAGE"; exit 0; }
    install_forkop_upgrade_bridge() { echo '2.7.6 bridge'; }
    upgrade_forkop_with_pinned_xrust() { echo 'pinned upgrade'; }
    main "$@"
)

for channel in stable canary; do
    fixture_mode=clean exercise --channel "$channel" > "$work/log"
    grep -Fxq 'downloading Forkop packages' "$work/log"
    grep -Fxq 'staging rust-x' "$work/log"
    for path in "$work/xrust" "$work/legacy-xrust"; do
        printf 'existing binary\n' > "$path"
        if fixture_mode=clean exercise --channel "$channel" > "$work/log" 2>&1; then
            echo "Clean installation accepted conflicting path $path" >&2
            exit 1
        fi
        grep -Fq "existing Xrust file at $path" "$work/log"
        if grep -Eq 'downloading Forkop packages|No proxy core is installed' "$work/log"; then
            echo "Installer did not report the conflict before downloading" >&2
            exit 1
        fi
        grep -Fxq 'existing binary' "$path"
        rm "$path"
        ln -s "$work/missing" "$path"
        if fixture_mode=clean exercise --channel "$channel" > "$work/log" 2>&1; then
            echo "Clean installation accepted dangling link $path" >&2
            exit 1
        fi
        grep -Fq "existing Xrust file at $path" "$work/log"
        ! grep -Fq 'downloading Forkop packages' "$work/log" || exit 1
        [ -L "$path" ]
        rm "$path"
    done
    # Do not let the early check suppress revalidation after the catalog.
    if fixture_mode=clean fixture_race=yes exercise --channel "$channel" > "$work/log" 2>&1; then
        echo 'Fresh Xrust conflict after catalog lookup was ignored' >&2
        exit 1
    fi
    grep -Fq "existing Xrust file at $work/xrust" "$work/log"
    grep -Fxq 'new file' "$work/xrust"
    rm "$work/xrust"
    touch "$work/xrust"
    for package in rust-x xrust; do
        fixture_mode=clean fixture_package="$package" fixture_catalog="$package" \
            exercise --channel "$channel" > "$work/log"
        grep -Fxq "staging $package" "$work/log"
    done
    if fixture_mode=clean fixture_package=xrust fixture_catalog=rust-x exercise --channel "$channel" > "$work/log" 2>&1; then
        echo 'Incompatible Xrust package identity accepted' >&2
        exit 1
    fi
    grep -Fq 'Installed xrust conflicts with expected rust-x' "$work/log"
    fixture_mode=update exercise --channel "$channel" > "$work/log"
    grep -Fxq '2.7.6 bridge' "$work/log"
    grep -Fxq 'pinned upgrade' "$work/log"
    rm "$work/xrust"
done
echo 'Full stable/canary fresh installs, Xrust conflicts and 2.x upgrade dispatch: OK'
