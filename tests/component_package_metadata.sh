#!/bin/sh
# Run on either OpenWrt VM. No package is installed.
set -eu
lib=${FORKOP_TEST_LIB:-/usr/lib/forkop}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
run() { FORKOP_LIB="$lib" ucode -L "$lib" "$lib/components/action.uc" package-info-fixture "$@"; }
validate() {
    result=$(run "$1" rust-x 0.0.74-r1) || fail 'valid package rejected'
    [ "$(printf '%s' "$result" | jsonfilter -e '@.size')" = 4 ] || fail 'header size overrides payload size'
    if run "$1" xrust 0.0.74-r1 >/dev/null 2>&1; then fail 'wrong package name accepted'; fi
    if run "$1" rust-x 0.0.74-r2 >/dev/null 2>&1; then fail 'wrong package version accepted'; fi
    if run "$work/missing" rust-x 0.0.74-r1 >/dev/null 2>&1; then fail 'missing package accepted'; fi
}

if ! command -v apk >/dev/null 2>&1; then
    mkdir -p "$work/control" "$work/data/usr/bin"
    printf 'UPX!' >"$work/data/usr/bin/xrust"
    cat >"$work/control/control" <<'IPK'
Package: rust-x
Version: 0.0.74-r1
Architecture: all
Installed-Size: 999999999
Description: Synthetic Xrust payload
IPK
    tar -czf "$work/data.tar.gz" -C "$work/data" .
    printf '2.0\n' >"$work/debian-binary"
    # Current readers accept OpenWrt SDK and Xrust control archive layouts.
    for member in ./control control; do
        tar -czf "$work/control.tar.gz" -C "$work/control" "$member"
        tar -czf "$work/payload.ipk" -C "$work" ./debian-binary ./control.tar.gz ./data.tar.gz
        validate "$work/payload.ipk"
    done
    echo 'PASS: IPK identity and data archive size'
fi

# Substitute only the APK metadata reader, using its current output format.
mkdir "$work/bin"
printf 'fixture\n' >"$work/payload.apk"
cat >"$work/bin/apk" <<'SH'
#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = --allow-untrusted ] && [ "$2" = adbdump ] && [ -f "$3" ] || exit 1
cat <<'ADB'
info:
  name: rust-x
  version: 0.0.74-r1
  arch: all
  installed-size: 999999999
paths:
  - name: usr/bin
    files:
      - name: xrust
        size: 4
ADB
SH
chmod 755 "$work/bin/apk"
PATH="$work/bin:$PATH" validate "$work/payload.apk"
echo 'PASS: APK metadata identity and actual file sizes'
