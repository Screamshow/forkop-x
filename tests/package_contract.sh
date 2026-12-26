#!/usr/bin/env bash
set -eo pipefail
export FORKOP_EDITION=full
unset IPKG_INSTROOT PKG_UPGRADE FORKOP_PACKAGE_RECOVERY

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FORKOP_MAKEFILE="$ROOT_DIR/forkop/Makefile"
FORKOP_CONFIG="$ROOT_DIR/forkop/files/etc/config/forkop"
BUILD_SCRIPT="$ROOT_DIR/build.sh"
BUILD_WORKFLOW="$ROOT_DIR/.github/workflows/build.yml"
FORKOP_LIB="$ROOT_DIR/forkop/files/usr/lib"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

require_file() {
  local file="$1"

  [ -r "$file" ] || fail "required file is missing: $file"
}

sorted_tokens() {
  # Keep duplicates visible and compare complete names, including the first one.
  awk '{ for (i = 1; i <= NF; i++) print $i }' <<<"$1" | LC_ALL=C sort
}

check_tokens() {
  diff -u <(sorted_tokens "$2") <(sorted_tokens "$3") ||
    fail "$1 does not match the Full package contract"
}

check_backend_dependencies() {
  local control="$1" make_depends make_conflicts ipk_depends ipk_conflicts
  # OpenWrt's package.mk supplies libc. Manual packages declare it explicitly.
  # BusyBox provides flock. nftables-json is required instead of virtual nftables.
  local required="ca-bundle kmod-inet-diag kmod-tun curl ucode ucode-mod-fs ucode-mod-uci kmod-nft-tproxy bind-dig nftables-json kmod-nft-nat ip-full"
  local conflicts="https-dns-proxy nextdns luci-app-passwall luci-app-passwall2 forkop-lite"
  make_depends=$(sed -n '/^define Package\/forkop$/,/^endef$/s/^[[:space:]]*DEPENDS:=//p' "$FORKOP_MAKEFILE")
  make_conflicts=$(sed -n '/^define Package\/forkop$/,/^endef$/s/^[[:space:]]*CONFLICTS:=//p' "$FORKOP_MAKEFILE")
  ipk_depends=$(sed -n 's/^Depends: //p' "$control")
  ipk_conflicts=$(sed -n 's/^Conflicts: //p' "$control")
  check_tokens 'Makefile DEPENDS' "+${required// / +}" "$make_depends"
  check_tokens 'Makefile CONFLICTS' "$conflicts" "$make_conflicts"
  check_tokens 'IPK Depends' "libc $required" "${ipk_depends//,/ }"
  check_tokens 'IPK Conflicts' "$conflicts" "${ipk_conflicts//,/ }"
  check_tokens 'APK depends' "libc $required !${conflicts// / !}" "$BACKEND_DEPENDS_APK"
}

require_file "$FORKOP_MAKEFILE"
require_file "$FORKOP_CONFIG"
require_file "$BUILD_SCRIPT"
require_file "$BUILD_WORKFLOW"
require_file "$FORKOP_LIB"

bash "$BUILD_SCRIPT" --help >/dev/null ||
  fail "build.sh must provide command-line usage"
if bash "$BUILD_SCRIPT" 1.2 >/dev/null 2>&1; then
  fail "build.sh must reject invalid release versions before building"
fi
if grep -Eq 'WSL_|WINDOWS_ARTIFACTS_DIR|SOURCE_ROOT_DIR|\.wsl-build|apt-get|sudo' "$BUILD_SCRIPT"; then
  fail "build.sh must remain a portable unprivileged Linux build entrypoint"
fi
grep -Fq 'SDK_DIR="${SDK_DIR:-$SDK_CACHE_DIR/extracted}"' "$BUILD_SCRIPT" ||
  fail "build.sh must reuse the prepared SDK cache independently of BUILD_DIR"
grep -Fq 'flock -n 9' "$BUILD_SCRIPT" ||
  fail "build.sh must reject concurrent package builds"
grep -Fq '[[ ! -f "$luci_src_dir/po2lmo.c" ]]' "$BUILD_SCRIPT" ||
  fail "build.sh must recover from an interrupted LuCI feed checkout"
[ "$(grep -Fc 'fakeroot sh -c' "$BUILD_SCRIPT")" -eq 1 ] ||
  fail "build.sh must use fakeroot for IPK ownership"
[ "$(grep -Fc 'unshare -r sh -c' "$BUILD_SCRIPT")" -eq 1 ] ||
  fail "build.sh must use a user namespace for APK ownership"
grep -Fq 'sudo apt-get install -y' "$BUILD_WORKFLOW" ||
  fail "build workflow must own host dependency installation"
grep -Fq 'sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0' "$BUILD_WORKFLOW" ||
  fail "Ubuntu 24.04 build workflow must allow unprivileged user namespaces"
grep -Fq './build.sh "$VERSION"' "$BUILD_WORKFLOW" ||
  fail "build workflow must invoke the public build entrypoint"
grep -Fq "replace('\\\\n', '\\n')" "$BUILD_WORKFLOW" ||
  fail "build workflow must normalize escaped release-note line breaks"
grep -Fq 'body: ${{ needs.preparation.outputs.release_notes }}' "$BUILD_WORKFLOW" ||
  fail "release action must receive normalized Markdown notes"

grep -Fq "command_exists(\"nft\")" "$ROOT_DIR/forkop/files/usr/lib/config/validator.uc" ||
  fail "runtime validation must reject a missing nft executable before applying rules"

grep -Fq "x.y.z or x.y.z-canary.N format" "$FORKOP_MAKEFILE" ||
  fail "forkop/Makefile must enforce stable and canary release version formats"
grep -Fq 'APK_INTERNAL_VERSION="${BASH_REMATCH[1]}_rc${BASH_REMATCH[2]}"' "$BUILD_SCRIPT" ||
  fail "build.sh must normalize canary APK versions to an APK-compatible revision"
grep -Fq "option component_update_check_enabled '1'" "$FORKOP_CONFIG" ||
  fail "new installations must enable component update checks by default"
grep -Fq "option config_version '1.0.5'" "$FORKOP_CONFIG" ||
  fail "new installations must start at the current configuration schema version"
for migration in interface_sections enable_component_checks http_connection_urls retired_secondary_rulesets \
    secondary_rulesets_mirror_v1 mirror_51343_ru_v1 bootstrap_dns_protocol_v1; do
  grep -Fq "list applied_migrations '$migration'" "$FORKOP_CONFIG" ||
    fail "new installations must mark $migration as applied"
done
grep -Fq '/usr/lib/forkop/config/migration.uc migrate' "$FORKOP_MAKEFILE" ||
  fail "OpenWrt package postinst must run configuration migrations"
[ "$(grep -Fc '/usr/lib/forkop/config/migration.uc migrate' "$BUILD_SCRIPT")" -ge 3 ] ||
  fail "manual IPK/APK package scripts must run configuration migrations after install and upgrade"

(
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  # Evaluate the real Full declarations and hooks without running the SDK build.
  source <(sed '/^main() (/,$d' "$BUILD_SCRIPT") 3.0.3 "$work/output"
  ROOT_DIR="$(dirname "$BUILD_SCRIPT")"
  [ "$BACKEND_PACKAGE" = forkop ] || fail "expected Full backend"
  write_backend_ipk_control "$work/ipk" 1024
  check_backend_dependencies "$work/ipk/control"
  write_backend_apk_scripts "$work/hooks"
  cp "$work/ipk/preinst" "$work/preinst"
  cmp "$work/preinst" "$work/hooks/backend-pre-install.sh" || fail "APK and IPK pin guards differ"
  read -r pin revision < "$ROOT_DIR/forkop/xrust-pin"
  export FORKOP_PREINST_ROOT="$work"
  mkdir -p "$work/usr/bin" "$work/usr/lib/opkg" "$work/etc/rc.d"
  cat > "$work/usr/bin/forkop" <<'SH'
#!/bin/sh
[ "$1" = package_postinst ] && [ "$FORKOP_LIB" = "$FORKOP_PREINST_ROOT/usr/lib/forkop" ] || exit 1
printf '%s\n' "$1" > "$FORKOP_TEST_RESTORE_LOG"
SH
  chmod 700 "$work/usr/bin/forkop"
  export FORKOP_TEST_RESTORE_LOG="$work/restore.log"
  if sh "$work/preinst" > "$work/log" 2>&1; then
    fail "native Forkop package must refuse uncoordinated installation on a legacy core"
  fi
  grep -Fq 'Run the official Forkop installer' "$work/log" || fail "missing installer guidance"
  [ ! -e "$work/restore.log" ] || fail "clean refusal must not invoke an installed callback"
  IPKG_INSTROOT="$work/offline" PKG_UPGRADE=1 sh "$work/preinst" upgrade 2.7.6
  cat > "$work/etc/rc.d/S98forkop-upgrade-recovery" <<'SH'
#!/bin/sh
[ "$1" = verify-preinst ] && [ "$2" = 3.0.3 ] && [ "$3" = "$FORKOP_TEST_PIN_PACKAGE" ]
SH
  export FORKOP_TEST_PIN_PACKAGE="$pin-$revision"
  chmod 700 "$work/etc/rc.d/S98forkop-upgrade-recovery"
  if sh "$work/preinst" > "$work/log" 2>&1; then
    fail "the mere presence of a journal must not bypass the exact version check"
  fi
  FORKOP_PACKAGE_RECOVERY=1 sh "$work/preinst"
  [ ! -e "$work/restore.log" ] || fail "offline or verified rollback must not invoke recovery"
  if PKG_UPGRADE=1 sh "$work/preinst" upgrade 2.7.6 > "$work/log" 2>&1; then
    fail "restoring the previous service must not allow the unsupported IPK upgrade"
  fi
  grep -Fxq package_postinst "$work/restore.log" || fail "IPK preinst must restore after the old prerm"
  rm "$work/restore.log"
  printf '#!/bin/sh\nprintf "xrust version %s\\nFeatures: fixture\\n"\n' "$pin" > "$work/usr/bin/xrust"
  chmod 700 "$work/usr/bin/xrust"
  printf 'Package: rust-x\nVersion: %s-999\nStatus: install ok installed\n\n' "$pin" > "$work/usr/lib/opkg/status"
  if sh "$work/preinst" 2> "$work/log"; then fail "mismatched IPK revision accepted"; fi
  printf 'Package: other\nVersion: 1.1.1-1\n\nPackage: rust-x\nVersion: %s-%s\nStatus: install ok installed\n\n' "$pin" "$revision" > "$work/usr/lib/opkg/status"
  PKG_UPGRADE=1 sh "$work/preinst" upgrade 3.0.2
  [ ! -e "$work/restore.log" ] || fail "native upgrade must not invoke recovery"
  mkdir -p "$work/lib/apk/db"
  printf 'P:rust-x\nV:%s-r%s\n\n' "$pin" "$revision" > "$work/lib/apk/db/installed"
  sh "$work/preinst"
  printf 'P:rust-x\nV:%s-r999\n\n' "$pin" > "$work/lib/apk/db/installed"
  if sh "$work/preinst" 2> "$work/log"; then fail "mismatched APK revision accepted"; fi

  if command -v ucode >/dev/null 2>&1; then
    updater="$FORKOP_LIB/components/updater.uc"
    [ "$(ucode "$updater" forkop-release-version-compare 3.0.3-canary.10 3.0.3)" = -1 ]
    [ "$(ucode "$updater" forkop-release-version-compare 3.0.3 3.0.3-canary.10)" = 1 ]
    [ "$(ucode "$updater" forkop-release-version-compare 3.0.3-canary.2 3.0.3-canary.10)" = -1 ]
    [ "$(ucode "$updater" forkop-release-version-compare 3.0.3 3.0.3)" = 0 ]

    printf '#!/bin/sh\nexit 7\n' > "$work/usr/bin/forkop"
    sed "s@/usr/bin/forkop@$work/usr/bin/forkop@g" "$work/hooks/backend-pre-deinstall.sh" > "$work/remove.uc"
    removal=0
    ucode "$work/remove.uc" || removal=$?
    [ "$removal" = 7 ] || fail "APK pre-deinstall hid backend cleanup failure"
  fi
)

(
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  mkdir "$work/output"
  printf 'old release\n' > "$work/output/forkop_3.0.2.ipk"
  printf 'complete earlier build\n' > "$work/output/forkop_3.0.3.apk"
  sed '/^main "\$@"$/d' "$BUILD_SCRIPT" > "$work/build-fixture.sh"
  cat >> "$work/build-fixture.sh" <<'SH'
ensure_host_deps() { :; }
build_app_root() { :; }
download_sdk_archive() { touch "$BUILD_DIR/download-attempted"; return 7; }
main "$@"
SH
  if BUILD_DIR="$work/build" SDK_CACHE_DIR="$work/sdk" bash "$work/build-fixture.sh" 3.0.3 "$work/output"; then
    fail 'failed SDK download returned success'
  fi
  [ -f "$work/build/download-attempted" ] || fail "fixture did not reach SDK download"
  grep -qx 'old release' "$work/output/forkop_3.0.2.ipk"
  grep -qx 'complete earlier build' "$work/output/forkop_3.0.3.apk"
  [ "$(find "$work/output" -mindepth 1 -maxdepth 1 | wc -l)" = 2 ]
)

if grep -Rqs 'forkop_dnsmasq_failsafe_restore_raw' \
  "$ROOT_DIR/forkop/files/usr/bin" \
  "$ROOT_DIR/forkop/files/usr/lib" \
  "$ROOT_DIR/forkop/files/etc/init.d"; then
  fail "duplicated raw dnsmasq failsafe restore shell owner is present"
fi

printf 'package contract checks passed\n'
