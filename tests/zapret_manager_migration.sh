#!/bin/sh
# Root-only sandbox tests. No host service or configuration is modified.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
box=$work/root
mkdir -p "$box/bin" "$box/lib" "$box/usr/bin" "$box/tmp" "$box/etc/init.d"
mkdir -p "$box/usr/lib/ucode"
mkdir -p "$box/dev"
: > "$box/dev/null"
cp /bin/busybox "$box/bin/"
cp -L /lib/libc.so "$box/lib/libc.so"
cp -L /lib/libgcc_s.so.1 "$box/lib/"
for loader in /lib/ld-musl-*.so.1; do cp -L "$loader" "$box/lib/"; done
for applet in sh awk cat grep sed head mktemp chmod rm tar cp mkdir sleep; do ln -s busybox "$box/bin/$applet"; done
cp /usr/bin/ucode "$box/usr/bin/"
cp -L /usr/lib/libucode.so.* /usr/lib/libjson-c.so.* "$box/usr/lib/"
cp /usr/lib/ucode/fs.so "$box/usr/lib/ucode/"
: > "$box/usr/lib/uhttpd_ubus.so"
cp "$ROOT/forkop/files/usr/share/forkop/zapret-manager-migrate.sh" "$box/migrate"
cat > "$box/usr/bin/curl" <<'EOF'
#!/bin/sh
echo "$*" >> /downloads
case "$TEST_SCENARIO:$*" in downloadfail:*|fallback:*mirror.test*) exit 1 ;; esac
for last; do :; done
cp /fixture "$last"
EOF
cat > "$box/usr/bin/ubus" <<'EOF'
#!/bin/sh
[ "$TEST_SCENARIO" != rpcfail ] || ! grep -q forkop-five-section-v1 /opt/zapret-manager-luci/backend.sh || exit 1
echo '{"dots":{}}'
EOF
chmod 0755 "$box/usr/bin/"*
for svc in rpcd uhttpd cron; do
    printf '#!/bin/sh\n[ "$1" = running ] || echo "%s $1" >> /service-mutations\n' "$svc" > "$box/etc/init.d/$svc"
    chmod 0755 "$box/etc/init.d/$svc"
done
cat > "$box/fixture" <<'EOF'
#!/bin/sh
# Version: 4.71.7
# Forkop-Manager-Contract: five-section-v1
# Emulate shared changes made by the ongoing job before the installer exits.
if [ "$TEST_SCENARIO" = busy ]; then
    echo concurrent-update >> /etc/hosts
    exit 1
fi
# Match the contracted installer boundary between preflight and mutation.
rm -rf \
    /tmp/zapret-manager-luci*
mkdir -p /opt/zapret-manager-luci /usr/libexec/rpcd /www/luci-static/resources/view/zapret-manager /www/zm /usr/share/luci/menu.d /usr/share/rpcd/acl.d
cat > /opt/zapret-manager-luci/backend.sh <<'BACKEND'
#!/bin/sh
ZM_VERSION="4.71.7"
ZM_FLAVOR="forkop-five-section-v1"
ZM_SCRIPT_URL="https://raw.githubusercontent.com/Screamshow/Zapret-Manager/main/ZapretManager_LuCI.sh"
BACKEND
[ "$TEST_SCENARIO" != installfail ] || exit 1
printf '#!/bin/sh\n' > /usr/libexec/rpcd/zapret-manager
chmod 0755 /usr/libexec/rpcd/zapret-manager /opt/zapret-manager-luci/backend.sh
echo '{}' > /usr/share/luci/menu.d/luci-app-zapret-manager.json
echo '' > /www/zm/app.js
ucode -e 'let fs=require("fs"),m={}; for(let page in ["dashboard","strategy","zapret2","hosts","terminal"]) m["admin/services/zapret-manager/"+page]={}; fs.writefile("/usr/share/luci/menu.d/luci-app-zapret-manager.json",sprintf("%J",m));'
for page in dashboard strategy zapret2 hosts terminal; do
    echo page > "/www/luci-static/resources/view/zapret-manager/$page.js"
    echo "{ id: '$page' }" >> /www/zm/app.js
done
for file in /www/zm/app.css /www/zm-webui.html /usr/share/rpcd/acl.d/luci-app-zapret-manager.json; do echo payload > "$file"; done
EOF
run() { TEST_SCENARIO=$1 chroot "$box" /bin/sh /migrate "$2" https://mirror.test; }
mkdir -p "$box/etc/config" "$box/etc/crontabs"
for file in config/zapret config/zapret2 config/uhttpd hosts crontabs/root; do echo "preserve $file" > "$box/etc/$file"; done
find "$box/etc" -type f -exec sha256sum {} \; | sort > "$work/settings.sha"
# No manager: no network or installation on package upgrade.
run normal migrate
[ ! -e "$box/downloads" ]

assert_external_preserved() {
    find "$box" -type f -exec sha256sum {} \; | sort > "$work/external.before"
    for mode in migrate install; do
        output=$(run normal "$mode")
        if ! printf '%s\n' "$output" | grep -qx 'FORKOP_ZM_CHANGED=0'; then
            echo "Independently managed Zapret Manager was replaced in $mode mode:" >&2
            printf '%s\n' "$output" >&2
            exit 1
        fi
        [ ! -e "$box/downloads" ]
        find "$box" -type f -exec sha256sum {} \; | sort > "$work/external.after"
        cmp "$work/external.before" "$work/external.after"
    done
}
backend=$box/opt/zapret-manager-luci/backend.sh
mkdir -p "${backend%/*}" "$box/usr/libexec/rpcd"
printf '#!/bin/sh\n' > "$box/usr/libexec/rpcd/zapret-manager"
for name in zms zmsA zmw; do
    printf '#!/bin/sh\nsh <(wget -q -O - https://raw.githubusercontent.com/StressOzz/Zapret-Manager/main/Zapret-Manager.sh)\n' > "$box/usr/bin/$name"
done
# The original 5.x, older and equal upstream versions keep their own source.
for version in 5.0.12 4.0 4.71.7; do
    printf 'ZM_VERSION="%s"\nZM_SCRIPT_URL="https://raw.githubusercontent.com/StressOzz/Zapret-Manager/refs/heads/main/ZapretManager_LuCI.sh"\n' "$version" > "$backend"
    assert_external_preserved
done
# Recognize an upstream CLI without a Web/LuCI panel.
rm "$backend" "$box/usr/libexec/rpcd/zapret-manager"
assert_external_preserved
# An upstream backend takes precedence over leftover fork launchers.
printf 'ZM_VERSION="5.0.12"\n' > "$backend"
for name in zms zmsA zmw; do sed -i 's/StressOzz/Screamshow/g' "$box/usr/bin/$name"; done
assert_external_preserved
rm "$backend"
printf '#!/bin/sh\n' > "$box/usr/libexec/rpcd/zapret-manager"
for mode in migrate install; do
    if run normal "$mode" > "$work/partial.output" 2>&1; then
        echo "RPC-only installation incorrectly reported success in $mode mode" >&2
        exit 1
    fi
    grep -qx 'FORKOP_ZM_ERROR=incomplete' "$work/partial.output"
    [ ! -e "$box/downloads" ]
done

# A fresh explicit installation still uses the fork and supports mirror fallback.
rm "$box/usr/libexec/rpcd/zapret-manager" "$box/usr/bin/zms" "$box/usr/bin/zmsA" "$box/usr/bin/zmw"
run fallback install
grep -q Screamshow "$box/usr/bin/zmw"
grep -qx 'ZM_VERSION="4.71.7"' "$backend"
before=$(wc -l < "$box/downloads")
run normal migrate
[ "$before" = "$(wc -l < "$box/downloads")" ]
output=$(run normal install)
printf '%s\n' "$output" | grep -qx 'FORKOP_ZM_CHANGED=0'
[ "$before" -lt "$(wc -l < "$box/downloads")" ]

# A newer healthy fork with a missing launcher is repaired offline, retaining
# both backend contents and version even when public sources are unavailable.
sed -i 's/4\.71\.7/5.0.12/' "$backend"
rm "$box/usr/bin/zmsA"
before=$(wc -l < "$box/downloads")
run downloadfail migrate
[ "$before" = "$(wc -l < "$box/downloads")" ]
grep -qx 'ZM_VERSION="5.0.12"' "$backend"
[ -x "$box/usr/bin/zmsA" ]
snapshot_content() {
    find "$box/opt" "$box/etc" "$box/www" "$box/usr/share" "$box/usr/libexec" \
        "$box/usr/bin/zms" "$box/usr/bin/zmsA" "$box/usr/bin/zmw" \
        -type f -exec sha256sum {} \; | sort
}
# An incomplete fork panel must not be downgraded during repair.
sed -i '/^ZM_FLAVOR=/d' "$backend"
snapshot_content > "$work/content.before"
for mode in migrate install; do
    output=$(run normal "$mode")
    printf '%s\n' "$output" | grep -qx 'FORKOP_ZM_CHANGED=0'
    snapshot_content > "$work/content.after"
    cmp "$work/content.before" "$work/content.after"
done
printf 'ZM_VERSION="4.71"\nZM_SCRIPT_URL="https://raw.githubusercontent.com/Screamshow/Zapret-Manager/main/ZapretManager_LuCI.sh"\n' > "$backend"
cp "$box/etc/hosts" "$work/hosts.before"
cp "$box/service-mutations" "$work/services.before"
if run busy migrate; then echo 'Busy installer unexpectedly succeeded'; exit 1; fi
grep -qx 'concurrent-update' "$box/etc/hosts"
cmp "$work/services.before" "$box/service-mutations"
cp "$work/hosts.before" "$box/etc/hosts"
# Partial fork panel, exact rollback of files, launchers, modes and settings.
archive_managed_paths() {
    tar -cpf "$1" -C "$box" opt/zapret-manager-luci usr/bin/zms usr/bin/zmsA usr/bin/zmw \
        etc/config/zapret etc/config/zapret2 etc/config/uhttpd etc/hosts etc/crontabs/root
}
for scenario in missingdependency downloadfail installfail rpcfail; do
    printf 'ZM_VERSION="4.71"\nZM_SCRIPT_URL="https://raw.githubusercontent.com/Screamshow/Zapret-Manager/main/ZapretManager_LuCI.sh"\n' > "$backend"
    chmod 0700 "$backend"
    archive_managed_paths "$work/before.tar"
    snapshot_content > "$work/content.before"
    if [ "$scenario" = missingdependency ]; then rm "$box/usr/lib/uhttpd_ubus.so"; fi
    if run "$scenario" migrate; then echo "Unexpected success: $scenario"; exit 1; fi
    archive_managed_paths "$work/after.tar"
    tar -tvf "$work/before.tar" | sort > "$work/before.list"
    tar -tvf "$work/after.tar" | sort > "$work/after.list"
    cmp "$work/before.list" "$work/after.list"
    snapshot_content > "$work/content.after"
    cmp "$work/content.before" "$work/content.after"
    grep -qx 'ZM_VERSION="4.71"' "$backend"
    : > "$box/usr/lib/uhttpd_ubus.so"
done
run normal migrate
grep -qx 'ZM_VERSION="4.71.7"' "$backend"
echo '#!/bin/sh custom launcher' > "$box/usr/bin/zms"
if run normal install; then echo 'Foreign launcher overwritten'; exit 1; fi
grep -q custom "$box/usr/bin/zms"
rm "$box/usr/bin/zms"
echo custom > "$box/user-launcher"
ln -s /user-launcher "$box/usr/bin/zms"
if run normal install; then echo 'Symlink launcher overwritten'; exit 1; fi
[ -L "$box/usr/bin/zms" ] && grep -qx custom "$box/user-launcher"
find "$box/etc" -type f -exec sha256sum {} \; | sort > "$work/settings-after.sha"
cmp "$work/settings.sha" "$work/settings-after.sha"

# Package postinst runs asynchronously outside the component lock. Exercise
# its real worker, including lock contention and non-retryable failures.
cp "$ROOT/forkop/files/usr/share/forkop/zapret-manager-upgrade.sh" "$box/upgrade"
cat > "$box/usr/bin/ucode" <<'EOF'
#!/bin/sh
n=0; [ ! -e /attempts ] || n=$(cat /attempts)
n=$((n + 1)); echo "$n" > /attempts
case "$*" in *'component-action zapret_manager migrate') ;; *) exit 2 ;; esac
[ "$FORKOP_LIB" = /usr/lib/forkop ] || exit 3
[ "$FORKOP_COMPONENT_BACKGROUND" = 1 ] || exit 4
if [ "$TEST_SCENARIO" = queuefail ]; then echo 'installer failed'; exit 1; fi
if [ "$n" -lt 2 ]; then exit 75; fi
echo 'migration verified'
EOF
printf '#!/bin/sh\nexit 0\n' > "$box/usr/bin/logger"
chmod 0755 "$box/usr/bin/logger"
run_worker() { FORKOP_LIB=/var/run/forkop/bytecode/deleted-generation TEST_SCENARIO=$1 chroot "$box" /bin/sh /upgrade run; }
run_worker queuebusy
[ "$(cat "$box/attempts")" = 2 ]
rm "$box/attempts"
if run_worker queuefail; then echo 'Worker ignored failure'; exit 1; fi
[ "$(cat "$box/attempts")" = 1 ]
rm "$box/attempts"
# Fresh Forkop installation must not queue a manager download.
rm -rf "$box/opt" "$box/usr/libexec/rpcd/zapret-manager"
rm -f "$box/usr/bin/zms" "$box/usr/bin/zmsA" "$box/usr/bin/zmw"
TEST_SCENARIO=queuebusy chroot "$box" /bin/sh /upgrade queue
[ ! -e "$box/attempts" ]
echo 'PASS: absent, independently managed panels and CLI, fork install/repair, downgrade prevention, fallback, idempotence, rollback'
echo 'PASS: package migration worker waits for lock and preserves absence'
