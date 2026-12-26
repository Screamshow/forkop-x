#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
TMP_DIR="$work"
sed -n '/^install_json_helper_path() {/,/^install_json_ucode() {/ { /^install_json_ucode() {/d; p; }' "$ROOT/install.sh" > "$work/functions.sh"
. "$work/functions.sh"
helper="$(install_json_helper_path)"

for package in rust-x xrust; do
  printf '{"schema":1,"name":"%s"}\n' "$package" > "$work/catalog.json"
  [ "$(ucode "$helper" core-package-name full < "$work/catalog.json")" = "$package" ]
  cat > "$work/catalog.json" <<EOF
{"schema":1,"name":"$package","version":"3.2.9","package_revision":1,"minimum_forkop_major":3,"assets":[{"package":"$package","format":"apk","architecture":"aarch64","name":"${package}_3.2.9-r1_aarch64.apk","url":"https://mirror.51343.ru/forkop/rust-x/releases/3.2.9/${package}_3.2.9-r1_aarch64.apk","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":123,"installed_size":456}]}
EOF
  ucode "$helper" core-package-plan "$package" aarch64 apk https://mirror.51343.ru < "$work/catalog.json" > "$work/plan"
  [ "$(cut -f1 "$work/plan")" = "https://mirror.51343.ru/forkop/rust-x/releases/3.2.9/${package}_3.2.9-r1_aarch64.apk" ]
  other=rust-x
  [ "$package" = rust-x ] && other=xrust
  cat > "$work/catalog.json" <<EOF
{"schema":1,"name":"$package","version":"3.2.9","package_revision":1,"minimum_forkop_major":3,"assets":[{"package":"$package","format":"apk","architecture":"aarch64","name":"${package}_3.2.9-r1_aarch64.apk","url":"https://mirror.51343.ru/forkop/rust-x/releases/3.2.9/${package}_3.2.9-r1_aarch64.apk","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":123,"installed_size":456},{"package":"$other","format":"apk","architecture":"aarch64","name":"${other}_3.2.9-r1_aarch64.apk","url":"https://mirror.51343.ru/forkop/rust-x/releases/3.2.9/${other}_3.2.9-r1_aarch64.apk","sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","size":123,"installed_size":456}]}
EOF
  if ucode "$helper" core-package-plan "$package" aarch64 apk https://mirror.51343.ru < "$work/catalog.json" > /dev/null; then
    echo "Mixed $package/$other catalog was accepted" >&2; exit 1
  fi
  cat > "$work/catalog.json" <<EOF
{"schema":1,"name":"$package","version":"3.2.9","package_revision":1,"minimum_forkop_major":3,"assets":[{"package":"$package","format":"apk","architecture":"aarch64","name":"${package}_3.2.9-r1_aarch64.apk","file":"${package}_3.2.9-r1_aarch64-wrong.apk","url":"https://mirror.51343.ru/forkop/rust-x/releases/3.2.9/${package}_3.2.9-r1_aarch64.apk","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","size":123,"installed_size":456}]}
EOF
  if ucode "$helper" core-package-plan "$package" aarch64 apk https://mirror.51343.ru < "$work/catalog.json" > /dev/null; then
    echo "$package catalog accepted a file/name mismatch" >&2; exit 1
  fi
done

printf '{"schema":1,"name":"rust-x-lite"}\n' > "$work/catalog.json"
if ucode "$helper" core-package-name full < "$work/catalog.json"; then
  echo 'Full accepted a Lite package name' >&2; exit 1
fi

sed -n '/^sing_box_is_present() {/,/^}/p; /^detect_installed_xrust_package() {/,/^}/p' "$ROOT/install.sh" > "$work/detect.sh"
cat >> "$work/detect.sh" <<'EOF'
pkg_is_installed() { case " ${INSTALLED_PACKAGES:-} " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
fail() { return 1; }
EOF
. "$work/detect.sh"
INSTALLED_PACKAGES=""
detect_installed_xrust_package
[ -z "$INSTALLED_XRUST_PACKAGE" ]
INSTALLED_PACKAGES="rust-x"
detect_installed_xrust_package
[ "$INSTALLED_XRUST_PACKAGE" = rust-x ]
INSTALLED_PACKAGES="xrust"
detect_installed_xrust_package
[ "$INSTALLED_XRUST_PACKAGE" = xrust ]
INSTALLED_PACKAGES="rust-x xrust"
if detect_installed_xrust_package; then
  echo 'Ambiguous dual installation was accepted' >&2; exit 1
fi

echo 'Installer Xrust package identity: OK'
