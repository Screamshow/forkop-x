#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_VERSION_FORMAT='x.y.z or x.y.z-canary.N'

usage() {
  cat <<EOF
Usage: $(basename "$0") <version> [output-directory]

Build Forkop IPK and APK packages. Set FORKOP_EDITION=lite for Forkop X Lite.
The version must use $RELEASE_VERSION_FORMAT.
EOF
}

validate_release_version() {
  local version="$1"

  if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-canary\.[0-9]+)?$ ]]; then
    echo "Expected release version in the form $RELEASE_VERSION_FORMAT" >&2
    return 1
  fi
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi

if [[ "${1:-}" == "--check-version" ]]; then
  if (( $# != 2 )); then
    usage >&2
    exit 2
  fi
  validate_release_version "$2" || exit 2
  printf '%s\n' "$2"
  exit 0
fi

if (( $# < 1 || $# > 2 )); then
  usage >&2
  exit 2
fi

RELEASE_VERSION="$1"
OUTPUT_DIR="${2:-$ROOT_DIR/dist/release-final}"

validate_release_version "$RELEASE_VERSION" || exit 2
# apk-tools requires prereleases to use its underscore form; artifact names,
# manifests and the embedded Forkop version retain the public canary.N form.
if [[ "$RELEASE_VERSION" =~ ^([0-9]+\.[0-9]+\.[0-9]+)-canary\.([0-9]+)$ ]]; then
  # apk-tools accepts the standard rc prerelease token, but not arbitrary
  # labels such as "canary". Its ordering is exactly what a canary needs:
  # rc.N < final and rc.N < rc.N+1.
  APK_INTERNAL_VERSION="${BASH_REMATCH[1]}_rc${BASH_REMATCH[2]}"
else
  APK_INTERNAL_VERSION="$RELEASE_VERSION"
fi

FORKOP_EDITION="${FORKOP_EDITION:-full}"
case "$FORKOP_EDITION" in
  full) BACKEND_PACKAGE=forkop; APP_PACKAGE=luci-app-forkop; I18N_PACKAGE=luci-i18n-forkop-ru ;;
  lite) BACKEND_PACKAGE=forkop-lite; APP_PACKAGE=luci-app-forkop-lite; I18N_PACKAGE=luci-i18n-forkop-lite-ru ;;
  *) echo "Invalid Forkop edition: $FORKOP_EDITION" >&2; exit 2 ;;
esac
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/.build}"
SDK_CACHE_BASE="${XDG_CACHE_HOME:-${HOME:-/var/cache}}"
SDK_CACHE_DIR="${SDK_CACHE_DIR:-$SDK_CACHE_BASE/forkop/openwrt-sdk}"
SDK_DIR="${SDK_DIR:-$SDK_CACHE_DIR/extracted}"
IPK_SDK_URL="${IPK_SDK_URL:-https://downloads.openwrt.org/releases/24.10.6/targets/x86/64/openwrt-sdk-24.10.6-x86-64_gcc-13.3.0_musl.Linux-x86_64.tar.zst}"
APK_SDK_URL="${APK_SDK_URL:-https://downloads.openwrt.org/releases/25.12.3/targets/x86/64/openwrt-sdk-25.12.3-x86-64_gcc-14.3.0_musl.Linux-x86_64.tar.zst}"

BACKEND_DESCRIPTION="Rule-based Forkop backend with Xrust orchestration"
APP_DESCRIPTION="Rule-based Forkop LuCI app with Xrust orchestration"
I18N_DESCRIPTION="Translation for luci-app-forkop - Русский (Russian)"
MAINTAINER="Screamshow <235684779+Screamshow@users.noreply.github.com>"
PROJECT_URL="https://github.com/Screamshow/forkop-x"
BACKEND_DEPENDS_IPK="libc, ca-bundle, kmod-inet-diag, kmod-tun, curl, ucode, ucode-mod-fs, ucode-mod-uci, kmod-nft-tproxy, bind-dig, nftables-json, kmod-nft-nat, ip-full"
BACKEND_DEPENDS_APK="bind-dig ca-bundle curl ip-full kmod-inet-diag kmod-nft-nat kmod-nft-tproxy kmod-tun libc nftables-json ucode ucode-mod-fs ucode-mod-uci !https-dns-proxy !nextdns !luci-app-passwall !luci-app-passwall2"
BACKEND_CONFLICTS_IPK="https-dns-proxy, nextdns, luci-app-passwall, luci-app-passwall2"
APP_DEPENDS_IPK="libc, luci-base, $BACKEND_PACKAGE, jsonfilter"
APP_DEPENDS_APK="libc luci-base $BACKEND_PACKAGE jsonfilter"
APP_CONFLICT_IPK=""
I18N_CONFLICT_IPK=""
I18N_DEPENDS_APK="libc $APP_PACKAGE"
if [[ "$FORKOP_EDITION" == lite ]]; then
  BACKEND_DESCRIPTION="Forkop X Lite backend with Xrust Lite orchestration"
  APP_DESCRIPTION="LuCI app for Forkop X Lite"
  BACKEND_CONFLICTS_IPK+=", forkop"
  BACKEND_DEPENDS_APK+=" !forkop"
  APP_CONFLICT_IPK="luci-app-forkop"
  APP_DEPENDS_APK+=" !$APP_CONFLICT_IPK"
  I18N_CONFLICT_IPK="luci-i18n-forkop-ru"
  I18N_DEPENDS_APK+=" !$I18N_CONFLICT_IPK"
else
  BACKEND_CONFLICTS_IPK+=", forkop-lite"
  BACKEND_DEPENDS_APK+=" !forkop-lite"
  APP_CONFLICT_IPK="luci-app-forkop-lite"
  APP_DEPENDS_APK+=" !$APP_CONFLICT_IPK"
  I18N_CONFLICT_IPK="luci-i18n-forkop-lite-ru"
  I18N_DEPENDS_APK+=" !$I18N_CONFLICT_IPK"
fi

ensure_host_deps() {
  local missing=()
  local commands=(
    curl
    fakeroot
    file
    flock
    gcc
    git
    make
    patch
    perl
    sha256sum
    tar
    unshare
    zstd
  )

  for cmd in "${commands[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    echo "Missing build dependencies: ${missing[*]}" >&2
    exit 1
  fi

  if ! unshare -r true >/dev/null 2>&1; then
    echo "Unprivileged user namespaces are required to build APK packages" >&2
    exit 1
  fi
}

download_sdk_archive() {
  local url="$1"
  local archive_path="$SDK_CACHE_DIR/$(basename "$url")"

  mkdir -p "$SDK_CACHE_DIR"
  if [[ ! -f "$archive_path" ]]; then
    echo "Downloading SDK: $url" >&2
    curl --fail --location --retry 3 --output "$archive_path.part" "$url"
    mv "$archive_path.part" "$archive_path"
  fi

  printf '%s\n' "$archive_path"
}

extract_sdk() {
  local kind="$1"
  local archive_path="$2"
  local sdk_url="$3"
  local destination="$SDK_DIR/$kind"
  local marker_file="$destination/.forkop-sdk-url"
  local temp_dir
  local extracted_root

  mkdir -p "$SDK_DIR"
  if [[ -d "$destination" && -f "$marker_file" ]] && [[ "$(cat "$marker_file")" == "$sdk_url" ]]; then
    printf '%s\n' "$destination"
    return 0
  fi

  rm -rf "$destination"
  temp_dir="$(mktemp -d "$SDK_DIR/.${kind}.XXXXXX")"
  trap 'rm -rf -- "$temp_dir"' EXIT
  tar --zstd -xf "$archive_path" -C "$temp_dir"
  extracted_root="$(find "$temp_dir" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  mv "$extracted_root" "$destination"
  printf '%s\n' "$sdk_url" > "$marker_file"
  rmdir "$temp_dir" 2>/dev/null || true
  trap - EXIT

  printf '%s\n' "$destination"
}

ensure_po2lmo() {
  local ipk_sdk_dir="$1"
  local po2lmo_bin="$ipk_sdk_dir/staging_dir/hostpkg/bin/po2lmo"
  local luci_src_dir="$ipk_sdk_dir/feeds/luci/modules/luci-base/src"

  if [[ -x "$po2lmo_bin" ]]; then
    printf '%s\n' "$po2lmo_bin"
    return 0
  fi

  (
    cd "$ipk_sdk_dir"
    if [[ ! -f "$luci_src_dir/po2lmo.c" ]]; then
      rm -rf feeds/luci
      ./scripts/feeds update luci >&2
    fi
  )

  if [[ ! -f "$luci_src_dir/po2lmo" ]]; then
    make -C "$luci_src_dir" po2lmo >&2
  fi

  printf '%s\n' "$luci_src_dir/po2lmo"
}

make_dir() {
  mkdir -p "$1"
}

normalize_package_root_modes() {
  local package_root="$1"

  find "$package_root" -type d -exec chmod 0755 {} +
  find "$package_root" -type f -exec chmod 0644 {} +
}

build_backend_root() {
  local output_root="$1"

  rm -rf "$output_root"
  make_dir "$output_root/etc/init.d"
  make_dir "$output_root/etc/config"
  make_dir "$output_root/usr/bin"
  make_dir "$output_root/usr/lib/forkop"
  make_dir "$output_root/usr/share/forkop/defaults"

  install -m 0755 "$ROOT_DIR/forkop/files/etc/init.d/forkop" "$output_root/etc/init.d/forkop"
  install -m 0755 "$ROOT_DIR/forkop/files/etc/init.d/forkop-xrust" "$output_root/etc/init.d/forkop-xrust"
  install -m 0755 "$ROOT_DIR/forkop/files/etc/init.d/forkop-support" "$output_root/etc/init.d/forkop-support"
  install -m 0755 "$ROOT_DIR/forkop/files/etc/init.d/forkop-tailscale" "$output_root/etc/init.d/forkop-tailscale"
  install -m 0644 "$ROOT_DIR/forkop/files/etc/config/forkop" "$output_root/etc/config/forkop"
  install -m 0644 "$ROOT_DIR/forkop/files/etc/config/forkop" "$output_root/usr/share/forkop/defaults/forkop"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/mirror-migration.sh" "$output_root/usr/share/forkop/mirror-migration.sh"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/zapret-manager-migrate.sh" "$output_root/usr/share/forkop/zapret-manager-migrate.sh"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/zapret-manager-upgrade.sh" "$output_root/usr/share/forkop/zapret-manager-upgrade.sh"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/package-init" "$output_root/usr/share/forkop/package-init"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/steering" "$output_root/usr/share/forkop/steering"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/steering-topology" "$output_root/usr/share/forkop/steering-topology"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/share/forkop/upgrade-recovery" "$output_root/usr/share/forkop/upgrade-recovery"
  install -m 0755 "$ROOT_DIR/forkop/files/usr/bin/forkop" "$output_root/usr/bin/forkop"
  cp -a "$ROOT_DIR/forkop/files/usr/lib/." "$output_root/usr/lib/forkop/"

  sed -i -e "s/__COMPILED_VERSION_VARIABLE__/${RELEASE_VERSION}/g" \
    -e "s/__COMPILED_EDITION_VARIABLE__/$FORKOP_EDITION/g" \
    "$output_root/usr/lib/forkop/core/constants.uc"

  normalize_package_root_modes "$output_root"
  chmod 0755 \
    "$output_root/etc/init.d/forkop" \
    "$output_root/etc/init.d/forkop-xrust" \
    "$output_root/etc/init.d/forkop-support" \
    "$output_root/etc/init.d/forkop-tailscale" \
    "$output_root/usr/lib/forkop/tailscale/lan.sh" \
    "$output_root/usr/lib/forkop/tailscale/transport.sh" \
    "$output_root/usr/lib/forkop/support/ssh-gate.sh" \
    "$output_root/usr/bin/forkop" \
    "$output_root/usr/share/forkop/mirror-migration.sh" \
    "$output_root/usr/share/forkop/zapret-manager-migrate.sh" \
    "$output_root/usr/share/forkop/zapret-manager-upgrade.sh" \
    "$output_root/usr/share/forkop/package-init" \
    "$output_root/usr/share/forkop/steering" \
    "$output_root/usr/share/forkop/steering-topology" \
    "$output_root/usr/share/forkop/upgrade-recovery"

  if [[ "$FORKOP_EDITION" == lite ]]; then
    printf '%s\n' lite > "$output_root/usr/share/forkop/edition"
    install -m 0644 "$ROOT_DIR/forkop/lite/yacd-cleanup.sh" "$ROOT_DIR/forkop/lite/yacd-stock.sha256" \
      "$output_root/usr/lib/forkop/service/"
    rm -rf -- "$output_root/usr/lib/forkop/"{support,tailscale}
    rm -f -- "$output_root/etc/init.d/forkop-"{support,tailscale} \
      "$output_root/usr/lib/forkop/service/proxy_transport.uc" \
      "$output_root/usr/share/forkop/zapret-manager-"{migrate,upgrade}.sh
    sed -i -E '/[[:space:]]option (enable_yacd|support_operator_ip|direct_proxy_enabled|direct_proxy_port)[[:space:]]/d' \
      "$output_root/etc/config/forkop" "$output_root/usr/share/forkop/defaults/forkop"
  fi
  sed -i -e "s/@FORKOP_EDITION@/$FORKOP_EDITION/g" "$output_root/usr/share/forkop/upgrade-recovery"
}

build_app_root() {
  local output_root="$1"

  rm -rf "$output_root"
  make_dir "$output_root/www"

  cp -a "$ROOT_DIR/luci-app-forkop/htdocs/." "$output_root/www/"
  sh "$ROOT_DIR/luci-app-forkop/stage-compact-assets.sh" "$ROOT_DIR/luci-app-forkop" "$output_root/www" "$FORKOP_EDITION"
  cp -a "$ROOT_DIR/luci-app-forkop/root/." "$output_root/"
  sed -i -e "s/__FORKOP_EDITION_VARIABLE__/$FORKOP_EDITION/g" \
    "$output_root/usr/share/ucode/luci/controller/forkop.uc"
  sed -i -e "s/__COMPILED_VERSION_VARIABLE__/${RELEASE_VERSION}/g" \
    "$output_root/www/luci-static/resources/view/forkop/main.js"

  normalize_package_root_modes "$output_root"
  find "$output_root/etc/uci-defaults" -type f -exec chmod 0755 {} + 2>/dev/null || true
}

build_i18n_root() {
  local output_root="$1"
  local po2lmo_bin="$2"
  local lmo_path="$output_root/usr/lib/lua/luci/i18n/forkop.ru.lmo"

  rm -rf "$output_root"
  make_dir "$output_root/etc/uci-defaults"
  make_dir "$(dirname "$lmo_path")"

  cat > "$output_root/etc/uci-defaults/$I18N_PACKAGE" <<'EOF'
uci set luci.languages.ru='Русский (Russian)'; uci commit luci
EOF

  "$po2lmo_bin" "$ROOT_DIR/luci-app-forkop/po/ru/forkop.po" "$lmo_path"

  normalize_package_root_modes "$output_root"
  find "$output_root/etc/uci-defaults" -type f -exec chmod 0755 {} + 2>/dev/null || true
}

generate_apk_metadata_files() {
  local package_name="$1"
  local package_root="$2"
  local conffile_path="${3:-}"
  local list_file="$package_root/lib/apk/packages/${package_name}.list"

  make_dir "$(dirname "$list_file")"
  (
    cd "$package_root"
    find . -type f ! -path './lib/apk/packages/*' | LC_ALL=C sort | sed 's#^\./#/#'
  ) > "$list_file"

  if [[ -n "$conffile_path" ]]; then
    local conffiles_file="$package_root/lib/apk/packages/${package_name}.conffiles"
    local conffiles_static_file="$package_root/lib/apk/packages/${package_name}.conffiles_static"
    local hash_value

    hash_value="$(sha256sum "$package_root$conffile_path" | awk '{print $1}')"
    printf '%s\n' "$conffile_path" > "$conffiles_file"
    printf '%s %s\n' "$conffile_path" "$hash_value" > "$conffiles_static_file"
  fi
}

installed_size_bytes() {
  du -sk "$1" | awk '{print $1 * 1024}'
}

write_backend_preinst() {
  local pin revision extra
  read -r pin revision extra < "$ROOT_DIR/forkop/xrust-pin"
  if [[ ! "$pin" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$revision" =~ ^[1-9][0-9]*$ || -n "$extra" ]]; then
    echo "Invalid Forkop Xrust package pin" >&2
    return 1
  fi
  sed -e "s/@XRUST_VERSION@/$pin/g" -e "s/@XRUST_REVISION@/$revision/g" \
    -e "s/@FORKOP_VERSION@/$1/g" -e "s/@FORKOP_EDITION@/$FORKOP_EDITION/g" \
    "$ROOT_DIR/forkop/package-preinst.sh"
}

write_backend_ipk_control() {
  local control_dir="$1"
  local installed_size="$2"

  rm -rf "$control_dir"
  make_dir "$control_dir"

  cat > "$control_dir/control" <<EOF
Package: ${BACKEND_PACKAGE}
Version: ${RELEASE_VERSION}
Depends: ${BACKEND_DEPENDS_IPK}
Conflicts: ${BACKEND_CONFLICTS_IPK}
License: GPL-2.0-or-later
Section: net
URL: ${PROJECT_URL}
Maintainer: ${MAINTAINER}
Architecture: all
Installed-Size: ${installed_size}
Description: ${BACKEND_DESCRIPTION}
EOF

  cat > "$control_dir/conffiles" <<'EOF'
/etc/config/forkop
EOF

  write_backend_preinst "$RELEASE_VERSION" > "$control_dir/preinst"

  cat > "$control_dir/postinst" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] && exit 0
FORKOP_LIB=/usr/lib/forkop ucode -L /usr/lib/forkop /usr/lib/forkop/config/migration.uc migrate || exit $?
/usr/share/forkop/mirror-migration.sh || exit $?
/usr/bin/forkop package_postinst
EOF

  cat > "$control_dir/prerm" <<'EOF'
#!/usr/bin/ucode

if (getenv("IPKG_INSTROOT") == null || getenv("IPKG_INSTROOT") == "") {
	let status = system("/usr/bin/forkop package_prerm " + (ARGV[0] || "") + " >/dev/null 2>&1");
	exit(status > 255 ? int(status / 256) : status);
}

exit(0);
EOF

  chmod 0755 "$control_dir/preinst" "$control_dir/postinst" "$control_dir/prerm"
}

write_app_ipk_control() {
  local control_dir="$1"
  local installed_size="$2"

  rm -rf "$control_dir"
  make_dir "$control_dir"

  cat > "$control_dir/control" <<EOF
Package: ${APP_PACKAGE}
Version: ${RELEASE_VERSION}
Depends: ${APP_DEPENDS_IPK}
License: GPL-2.0-or-later
Section: luci
URL: ${PROJECT_URL}
Maintainer: ${MAINTAINER}
Architecture: all
Installed-Size: ${installed_size}
Description: ${APP_DESCRIPTION}
EOF
  if [[ -n "$APP_CONFLICT_IPK" ]]; then
    printf 'Conflicts: %s\n' "$APP_CONFLICT_IPK" >> "$control_dir/control"
  fi

  cat > "$control_dir/postinst" <<'EOF'
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
default_postinst $0 $@
EOF

  cat > "$control_dir/prerm" <<'EOF'
#!/bin/sh
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
default_prerm $0 $@
EOF

  chmod 0755 "$control_dir/postinst" "$control_dir/prerm"
}

write_i18n_ipk_control() {
  local control_dir="$1"
  local installed_size="$2"

  rm -rf "$control_dir"
  make_dir "$control_dir"

  cat > "$control_dir/control" <<EOF
Package: ${I18N_PACKAGE}
Version: ${RELEASE_VERSION}
Depends: libc, ${APP_PACKAGE}
License: GPL-2.0-or-later
Section: luci
URL: ${PROJECT_URL}
Maintainer: ${MAINTAINER}
Architecture: all
Installed-Size: ${installed_size}
Description: ${I18N_DESCRIPTION}
EOF
  if [[ -n "$I18N_CONFLICT_IPK" ]]; then
    printf 'Conflicts: %s\n' "$I18N_CONFLICT_IPK" >> "$control_dir/control"
  fi

  cat > "$control_dir/postinst" <<'EOF'
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
default_postinst $0 $@
EOF

  cat > "$control_dir/prerm" <<'EOF'
#!/bin/sh
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
default_prerm $0 $@
EOF

  chmod 0755 "$control_dir/postinst" "$control_dir/prerm"
}

build_ipk_package() {
  local ipkg_build_bin="$1"
  local package_name="$2"
  local data_root="$3"
  local control_root="$4"
  local output_file="$5"
  local build_dir="$BUILD_DIR/manual/ipk-${package_name}"
  local package_root="$build_dir/pkg"
  local built_file

  rm -rf "$build_dir"
  make_dir "$package_root/CONTROL"

  cp -a "$data_root/." "$package_root/"
  cp -a "$control_root/." "$package_root/CONTROL/"

  rm -f "$output_file"
  fakeroot sh -c '
    chown -R 0:0 "$1"
    exec "$2" "$1" "$3"
  ' sh "$package_root" "$ipkg_build_bin" "$build_dir" >/dev/null

  built_file="$build_dir/${package_name}_${RELEASE_VERSION}_all.ipk"
  [ -f "$built_file" ] || {
    echo "Expected IPK artifact not found: $built_file" >&2
    exit 1
  }

  mv "$built_file" "$output_file"
}

write_backend_apk_scripts() {
  local scripts_dir="$1"

  rm -rf "$scripts_dir"
  make_dir "$scripts_dir"

  write_backend_preinst "$APK_INTERNAL_VERSION" > "$scripts_dir/backend-pre-install.sh"

  cat > "$scripts_dir/backend-post-install.sh" <<'EOF'
#!/usr/bin/ucode
if (getenv("IPKG_INSTROOT") == null || getenv("IPKG_INSTROOT") == "")
    exit(system("FORKOP_LIB=/usr/lib/forkop ucode -L /usr/lib/forkop /usr/lib/forkop/config/migration.uc migrate && /usr/share/forkop/mirror-migration.sh && /usr/bin/forkop package_postinst"));
exit(0);
EOF

  cat > "$scripts_dir/backend-pre-deinstall.sh" <<'EOF'
#!/usr/bin/ucode

if (getenv("IPKG_INSTROOT") == null || getenv("IPKG_INSTROOT") == "") {
	let status = system("/usr/bin/forkop package_prerm remove");
	exit(status > 255 ? int(status / 256) : status);
}

exit(0);
EOF

  write_backend_preinst "$APK_INTERNAL_VERSION" > "$scripts_dir/backend-pre-upgrade.sh"
  cat >> "$scripts_dir/backend-pre-upgrade.sh" <<'EOF'
[ -n "${IPKG_INSTROOT:-}" ] && exit 0
/usr/bin/forkop package_prerm upgrade >/dev/null 2>&1
EOF

  cat > "$scripts_dir/backend-post-upgrade.sh" <<'EOF'
#!/usr/bin/ucode
if (getenv("IPKG_INSTROOT") == null || getenv("IPKG_INSTROOT") == "")
    exit(system("FORKOP_LIB=/usr/lib/forkop ucode -L /usr/lib/forkop /usr/lib/forkop/config/migration.uc migrate && /usr/share/forkop/mirror-migration.sh && /usr/bin/forkop package_postinst"));
exit(0);
EOF

  chmod 0755 "$scripts_dir"/backend-*.sh
}

write_app_apk_scripts() {
  local scripts_dir="$1"

  make_dir "$scripts_dir"

  cat > "$scripts_dir/app-pre-install.sh" <<'EOF'
#!/bin/sh
exit 0
EOF

  cat > "$scripts_dir/app-post-install.sh" <<'EOF'
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="luci-app-forkop"
add_group_and_user
default_postinst
EOF

  cat > "$scripts_dir/app-pre-deinstall.sh" <<'EOF'
#!/bin/sh
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="luci-app-forkop"
default_prerm
exit 0
EOF

  cat > "$scripts_dir/app-pre-upgrade.sh" <<'EOF'
#!/bin/sh
exit 0
EOF

  cat > "$scripts_dir/app-post-upgrade.sh" <<'EOF'
#!/bin/sh
export PKG_UPGRADE=1
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="luci-app-forkop"
add_group_and_user
default_postinst
EOF

  sed -i -e "s/pkgname=\"luci-app-forkop\"/pkgname=\"$APP_PACKAGE\"/" "$scripts_dir"/app-*.sh
  chmod 0755 "$scripts_dir"/app-*.sh
}

write_i18n_apk_scripts() {
  local scripts_dir="$1"

  make_dir "$scripts_dir"

  cat > "$scripts_dir/i18n-pre-install.sh" <<'EOF'
#!/bin/sh
exit 0
EOF

  cat > "$scripts_dir/i18n-post-install.sh" <<'EOF'
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="luci-i18n-forkop-ru"
add_group_and_user
default_postinst
EOF

  cat > "$scripts_dir/i18n-pre-deinstall.sh" <<'EOF'
#!/bin/sh
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="luci-i18n-forkop-ru"
default_prerm
EOF

  cat > "$scripts_dir/i18n-pre-upgrade.sh" <<'EOF'
#!/bin/sh
exit 0
EOF

  cat > "$scripts_dir/i18n-post-upgrade.sh" <<'EOF'
#!/bin/sh
export PKG_UPGRADE=1
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="luci-i18n-forkop-ru"
add_group_and_user
default_postinst
EOF

  sed -i -e "s/pkgname=\"luci-i18n-forkop-ru\"/pkgname=\"$I18N_PACKAGE\"/" "$scripts_dir"/i18n-*.sh
  chmod 0755 "$scripts_dir"/i18n-*.sh
}

build_apk_package() {
  local apk_bin="$1"
  local package_name="$2"
  local package_version="$3"
  local description="$4"
  local depends="$5"
  local files_root="$6"
  local scripts_dir="$7"
  local script_prefix="$8"
  local output_file="$9"
  local temp_root="$BUILD_DIR/manual/${package_name}.apk-root"
  local temp_scripts="$BUILD_DIR/manual/${package_name}.apk-scripts"
  local maintainer="${10}"

  rm -rf "$temp_root" "$temp_scripts"
  cp -a "$files_root" "$temp_root"
  cp -a "$scripts_dir" "$temp_scripts"

  unshare -r sh -c '
    chown -R 0:0 "$1" "$2"
    shift 2
    exec "$@"
  ' sh "$temp_root" "$temp_scripts" \
    "$apk_bin" mkpkg \
    --files "$temp_root" \
    --output "$output_file" \
    -I "name:${package_name}" \
    -I "version:${package_version}" \
    -I "description:${description}" \
    -I "arch:noarch" \
    -I "license:GPL-2.0-or-later" \
    -I "origin:$BACKEND_PACKAGE" \
    -I "maintainer:${maintainer}" \
    -I "url:${PROJECT_URL}" \
    -I "depends:${depends}" \
    -s "pre-install:${temp_scripts}/${script_prefix}-pre-install.sh" \
    -s "post-install:${temp_scripts}/${script_prefix}-post-install.sh" \
    -s "pre-deinstall:${temp_scripts}/${script_prefix}-pre-deinstall.sh" \
    -s "pre-upgrade:${temp_scripts}/${script_prefix}-pre-upgrade.sh" \
    -s "post-upgrade:${temp_scripts}/${script_prefix}-post-upgrade.sh"
}

verify_ipk_metadata() {
  local package_file="$1"
  local expected_package="$2"
  local expected_version="$3"
  local tmp_dir

  tmp_dir="$(mktemp -d)"
  tar -xzf "$package_file" -C "$tmp_dir"
  tar -xzf "$tmp_dir/control.tar.gz" -C "$tmp_dir"
  grep -q "^Package: ${expected_package}$" "$tmp_dir/control"
  grep -q "^Version: ${expected_version}$" "$tmp_dir/control"
  if [[ "$expected_package" == "$BACKEND_PACKAGE" ]]; then
    grep -q "^Conflicts: ${BACKEND_CONFLICTS_IPK}$" "$tmp_dir/control"
  fi
  rm -rf "$tmp_dir"
}

verify_apk_metadata() {
  local apk_bin="$1"
  local package_file="$2"
  local expected_package="$3"
  local expected_version="$4"
  local dump_file

  dump_file="$(mktemp)"
  "$apk_bin" adbdump "$package_file" > "$dump_file"
  grep -q "^  name: ${expected_package}$" "$dump_file"
  grep -q "^  version: ${expected_version}$" "$dump_file"
  if [[ "$expected_package" == "$BACKEND_PACKAGE" ]]; then
    for conflict in ${BACKEND_CONFLICTS_IPK//,/}; do
      grep -q "^[[:space:]]*- '!${conflict}'$" "$dump_file"
    done
  fi
  rm -f "$dump_file"
}

cleanup_work_dir() {
  rm -rf "$BUILD_DIR/manual" "$BUILD_DIR/ipk-build.log"
}

print_summary() {
  local output_dir="$1"

  echo "Build root: $ROOT_DIR"
  echo "Output dir: $output_dir"
  echo "Artifacts:"
  find "$output_dir" -maxdepth 1 -type f \( -name '*.ipk' -o -name '*.apk' \) | sort
}

main() (
  local output_dir
  local ipk_archive
  local apk_archive
  local ipk_sdk_dir
  local apk_sdk_dir
  local po2lmo_bin
  local ipkg_build_bin
  local apk_bin
  local manual_root="$BUILD_DIR/manual"
  local backend_root="$manual_root/backend-root"
  local app_root="$manual_root/app-root"
  local i18n_root="$manual_root/i18n-root"
  local backend_control="$manual_root/backend-ipk-control"
  local app_control="$manual_root/app-ipk-control"
  local i18n_control="$manual_root/i18n-ipk-control"
  local apk_scripts="$manual_root/apk-scripts"
  local backend_size
  local app_size
  local i18n_size

  ensure_host_deps

  mkdir -p "$BUILD_DIR" "$SDK_CACHE_DIR"
  exec 9>"$SDK_CACHE_DIR/.build.lock"
  if ! flock -n 9; then
    echo "Another Forkop package build is already running" >&2
    exit 1
  fi
  mkdir -p "$OUTPUT_DIR"
  output_dir="$(mktemp -d "$OUTPUT_DIR/.forkop-build.XXXXXX")"
  trap 'rm -rf -- "$output_dir"' EXIT

  # Reject stale generated LuCI assets before downloading the OpenWrt SDKs.
  build_app_root "$app_root"

  ipk_archive="$(download_sdk_archive "$IPK_SDK_URL")"
  apk_archive="$(download_sdk_archive "$APK_SDK_URL")"
  ipk_sdk_dir="$(extract_sdk ipk "$ipk_archive" "$IPK_SDK_URL")"
  apk_sdk_dir="$(extract_sdk apk "$apk_archive" "$APK_SDK_URL")"

  po2lmo_bin="$(ensure_po2lmo "$ipk_sdk_dir")"
  ipkg_build_bin="$ipk_sdk_dir/scripts/ipkg-build"
  apk_bin="$apk_sdk_dir/staging_dir/host/bin/apk"
  [[ -x "$ipkg_build_bin" ]] || { echo "ipkg-build not found at $ipkg_build_bin" >&2; exit 1; }
  [[ -x "$apk_bin" ]] || { echo "apk host tool not found at $apk_bin" >&2; exit 1; }

  build_backend_root "$backend_root"
  build_i18n_root "$i18n_root" "$po2lmo_bin"

  backend_size="$(installed_size_bytes "$backend_root")"
  app_size="$(installed_size_bytes "$app_root")"
  i18n_size="$(installed_size_bytes "$i18n_root")"

  write_backend_ipk_control "$backend_control" "$backend_size"
  write_app_ipk_control "$app_control" "$app_size"
  write_i18n_ipk_control "$i18n_control" "$i18n_size"

  build_ipk_package \
    "$ipkg_build_bin" \
    "${BACKEND_PACKAGE}" \
    "$backend_root" \
    "$backend_control" \
    "$output_dir/${BACKEND_PACKAGE}_${RELEASE_VERSION}.ipk"

  build_ipk_package \
    "$ipkg_build_bin" \
    "${APP_PACKAGE}" \
    "$app_root" \
    "$app_control" \
    "$output_dir/${APP_PACKAGE}_${RELEASE_VERSION}.ipk"

  build_ipk_package \
    "$ipkg_build_bin" \
    "${I18N_PACKAGE}" \
    "$i18n_root" \
    "$i18n_control" \
    "$output_dir/${I18N_PACKAGE}_${RELEASE_VERSION}.ipk"

  generate_apk_metadata_files "${BACKEND_PACKAGE}" "$backend_root" "/etc/config/forkop"
  generate_apk_metadata_files "${APP_PACKAGE}" "$app_root"
  generate_apk_metadata_files "${I18N_PACKAGE}" "$i18n_root"
  write_backend_apk_scripts "$apk_scripts"
  write_app_apk_scripts "$apk_scripts"
  write_i18n_apk_scripts "$apk_scripts"

  build_apk_package \
    "$apk_bin" \
    "${BACKEND_PACKAGE}" \
    "$APK_INTERNAL_VERSION" \
    "$BACKEND_DESCRIPTION" \
    "$BACKEND_DEPENDS_APK" \
    "$backend_root" \
    "$apk_scripts" \
    "backend" \
    "$output_dir/${BACKEND_PACKAGE}_${RELEASE_VERSION}.apk" \
    "$MAINTAINER"

  build_apk_package \
    "$apk_bin" \
    "${APP_PACKAGE}" \
    "$APK_INTERNAL_VERSION" \
    "$APP_DESCRIPTION" \
    "$APP_DEPENDS_APK" \
    "$app_root" \
    "$apk_scripts" \
    "app" \
    "$output_dir/${APP_PACKAGE}_${RELEASE_VERSION}.apk" \
    "$MAINTAINER"

  build_apk_package \
    "$apk_bin" \
    "${I18N_PACKAGE}" \
    "$APK_INTERNAL_VERSION" \
    "$I18N_DESCRIPTION" \
    "$I18N_DEPENDS_APK" \
    "$i18n_root" \
    "$apk_scripts" \
    "i18n" \
    "$output_dir/${I18N_PACKAGE}_${RELEASE_VERSION}.apk" \
    "$MAINTAINER"

  verify_ipk_metadata "$output_dir/${BACKEND_PACKAGE}_${RELEASE_VERSION}.ipk" "${BACKEND_PACKAGE}" "$RELEASE_VERSION"
  verify_ipk_metadata "$output_dir/${APP_PACKAGE}_${RELEASE_VERSION}.ipk" "${APP_PACKAGE}" "$RELEASE_VERSION"
  verify_ipk_metadata "$output_dir/${I18N_PACKAGE}_${RELEASE_VERSION}.ipk" "${I18N_PACKAGE}" "$RELEASE_VERSION"
  verify_apk_metadata "$apk_bin" "$output_dir/${BACKEND_PACKAGE}_${RELEASE_VERSION}.apk" "${BACKEND_PACKAGE}" "$APK_INTERNAL_VERSION"
  verify_apk_metadata "$apk_bin" "$output_dir/${APP_PACKAGE}_${RELEASE_VERSION}.apk" "${APP_PACKAGE}" "$APK_INTERNAL_VERSION"
  verify_apk_metadata "$apk_bin" "$output_dir/${I18N_PACKAGE}_${RELEASE_VERSION}.apk" "${I18N_PACKAGE}" "$APK_INTERNAL_VERSION"

  # All six packages have passed verification. Keep artifacts of other
  # versions, and leave the existing release untouched if building fails.
  mv -- "$output_dir"/*.ipk "$output_dir"/*.apk "$OUTPUT_DIR/"
  cleanup_work_dir
  print_summary "$OUTPUT_DIR"
)

main "$@"
