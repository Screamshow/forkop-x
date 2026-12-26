#!/bin/sh
set -eu

repo="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
PATH="$work/bin:$PATH"
export PATH
cat > "$work/bin/apk" <<'SH'
#!/bin/sh
exit 0
SH
chmod 700 "$work/bin/apk"
sed -e 's/@XRUST_VERSION@/0.0.45/g' -e 's/@XRUST_REVISION@/1/g' \
    -e 's/@FORKOP_VERSION@/3.0.0/g' -e 's/@FORKOP_EDITION@/full/g' \
    "$repo/forkop/package-preinst.sh" > "$work/full-preinst"

make_root() {
    root="$work/$1"
    mkdir -p "$root/lib/apk/db" "$root/usr/bin" "$root/usr/lib/opkg" "$root/etc/rc.d"
    cat > "$root/usr/bin/xrust" <<'SH'
#!/bin/sh
case "$(cat "$FORKOP_PREINST_ROOT/edition")" in
    lite) printf 'xrust version 0.0.45\nEdition: lite\n' ;;
    *) printf 'xrust version 0.0.45\nEdition: full\n' ;;
esac
SH
    chmod 700 "$root/usr/bin/xrust"
    cat > "$root/etc/rc.d/S98forkop-upgrade-recovery" <<'SH'
#!/bin/sh
exit 0
SH
    chmod 700 "$root/etc/rc.d/S98forkop-upgrade-recovery"
}

write_apk_db() {
    root="$1"
    shift
    : > "$root/lib/apk/db/installed"
    for package do printf 'P:%s\nV:0.0.45-r1\n\n' "$package" >> "$root/lib/apk/db/installed"; done
}

write_opkg_db() {
    root="$1"
    shift
    : > "$root/usr/lib/opkg/status"
    for package do
        printf 'Package: %s\nVersion: 0.0.45-1\nStatus: install user installed\n\n' "$package" >> "$root/usr/lib/opkg/status"
    done
}

for name in rust-x xrust; do
    make_root "single-$name"
    root="$work/single-$name"
    echo full > "$root/edition"
    write_apk_db "$root" "$name"
    FORKOP_PREINST_ROOT="$root" sh "$work/full-preinst" install
done

for name in rust-x xrust; do
    make_root "single-opkg-$name"
    root="$work/single-opkg-$name"
    echo full > "$root/edition"
    write_opkg_db "$root" "$name"
    FORKOP_PREINST_ROOT="$root" sh "$work/full-preinst" install
done

make_root ambiguous
root="$work/ambiguous"
echo full > "$root/edition"
write_apk_db "$root" rust-x xrust
if FORKOP_PACKAGE_RECOVERY=1 FORKOP_PREINST_ROOT="$root" sh "$work/full-preinst" install; then
    echo 'Full package preinst accepted two installed package IDs' >&2
    exit 1
fi

make_root ambiguous-opkg
root="$work/ambiguous-opkg"
echo full > "$root/edition"
write_opkg_db "$root" rust-x xrust
if FORKOP_PREINST_ROOT="$root" sh "$work/full-preinst" install; then
    echo 'Full opkg package preinst accepted two installed package IDs' >&2
    exit 1
fi

for format in apk opkg; do
    make_root "lite-$format"
    root="$work/lite-$format"
    echo lite > "$root/edition"
    "write_${format}_db" "$root" rust-x-lite
    if FORKOP_PREINST_ROOT="$root" sh "$work/full-preinst" install; then
        echo 'Full preinst accepted a Lite package' >&2
        exit 1
    fi
    "write_${format}_db" "$root" rust-x
    if FORKOP_PREINST_ROOT="$root" sh "$work/full-preinst" install; then
        echo 'Full preinst accepted a Lite executable' >&2
        exit 1
    fi
done
echo 'Full preinst accepts either Full package ID and rejects ambiguous or Lite installs'
