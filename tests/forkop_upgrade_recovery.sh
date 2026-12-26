#!/bin/sh
set -eu

root_repo="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
recovery="$root_repo/forkop/files/usr/share/forkop/upgrade-recovery"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
PATH="$work/bin:$PATH"
export PATH

cat > "$work/bin/apk" <<'SH'
#!/bin/sh
set -eu
root="$FORKOP_PACKAGE_RECOVERY_ROOT"
case "$1" in
    --preserve-env) shift ;;
esac
case "$1" in
    list)
        name="$4"
        [ ! -f "$root/packages/$name" ] || printf '%s %s\n' "$name" "$(cat "$root/packages/$name")"
        ;;
    list-installed)
        name="$2"
        [ ! -f "$root/packages/$name" ] || printf '%s - %s\n' "$name" "$(cat "$root/packages/$name")"
        ;;
    del|remove)
        simulate=0
        for name do
            case "$name" in --simulate|--noaction) simulate=1 ;; esac
        done
        if [ "$simulate" = 1 ]; then
            if [ "${0##*/}" = opkg ]; then
                printf 'Removing package %s from root...\n' "$name"
            else
                printf '(1/1) Purging %s (%s)\nOK: simulated\n' "$name" "$(cat "$root/packages/$name")"
            fi
            exit 0
        fi
        rm -f "$root/packages/$name"
        ;;
    add|install)
        [ -x "$FORKOP_INIT" ]
        for file do
            case "$file" in *.apk|*.ipk) ;; *) continue ;; esac
            read -r name version < "$file"
            printf '%s\n' "$name" >> "$root/install-order"
            if [ "${FAIL_PACKAGE:-}" = "$name" ]; then exit 1; fi
            printf '%s\n' "$version" > "$root/packages/$name"
            case "$name" in
                forkop) echo 'modified by postinst' > "$root/etc/config/forkop" ;;
            esac
        done
        ;;
    *) exit 1 ;;
esac
SH
chmod 700 "$work/bin/apk"
cp "$work/bin/apk" "$work/bin/opkg"

cat > "$work/bin/logger" <<'SH'
#!/bin/sh
exit 0
SH
cp "$work/bin/logger" "$work/bin/sync"
chmod 700 "$work/bin/logger" "$work/bin/sync"
cat > "$work/bin/jsonfilter" <<'SH'
#!/bin/sh
case "$2" in
    '@.running') cut -d: -f1 ;;
    '@.dns_configured') cut -d: -f2 ;;
    *) exit 1 ;;
esac
SH
chmod 700 "$work/bin/jsonfilter"

arg_root="$work/begin-prepare"
mkdir -p "$arg_root/packages" "$arg_root/config" "$arg_root/staged"
echo 0.0.45-r1 > "$arg_root/packages/rust-x"
printf 'forkop 3.0.0\n' > "$arg_root/staged/forkop.apk"
printf 'luci-app-forkop 3.0.0\n' > "$arg_root/staged/luci-app-forkop.apk"
printf 'rust-x 0.0.45-r1\n' > "$arg_root/staged/rust-x.apk"
printf 'previous settings\n' > "$arg_root/config/forkop"
tar -czf "$arg_root/configuration.tar.gz" -C "$arg_root/config" forkop
{
    cat <<'UC'
let captured = null;
let fs = require("fs");
function write_file(path, data) { return fs.writefile(path, data) != null; }
function is_apk() { return true; }
function command_from_args(args) { captured = args; return "captured"; }
function run_logged(label, command) { return command == "captured" && system(["sh", ...captured]) == 0; }
function assert(value, message) { if (!value) die(message + "\n"); }
let UPGRADE_RECOVERY_SCRIPT = "", tmp_dir = "", forkop_was_enabled = true, forkop_was_running = true,
    forkop_configuration_backup = "", forkop_package_init = "",
    upgrade_recovery_owned = false;
UC
    sed -n '/^function begin_forkop_upgrade_recovery(/,/^}/p' "$root_repo/forkop/files/usr/lib/components/action.uc"
    cat <<'UC'
let repo = ARGV[0], fixture = ARGV[1];
UPGRADE_RECOVERY_SCRIPT = repo + "/forkop/files/usr/share/forkop/upgrade-recovery";
tmp_dir = fixture + "/staged";
forkop_configuration_backup = fixture + "/configuration.tar.gz";
forkop_package_init = fixture + "/package-init";
let old = [{ name: "rust-x", version: "0.0.45-r1", path: fixture + "/staged/rust-x.apk" },
    { name: "forkop", version: "3.0.0", path: fixture + "/staged/forkop.apk" },
    { name: "luci-app-forkop", version: "3.0.0", path: fixture + "/staged/luci-app-forkop.apk" }];
assert(begin_forkop_upgrade_recovery(old, "0.0.45-r1", { name: "xrust", version: "0.0.46-r1" }),
    "real recovery prepare command failed");
assert(length(captured) == 12 && captured[7] == tmp_dir + "/recovery-packages.tsv" &&
    captured[8] == "native" && captured[9] == "1" && captured[10] == "xrust" && captured[11] == "0.0.46-r1",
    "rename ID/version did not follow core_mode/running/plan arguments");
let saved = fs.readfile(fixture + "/etc/forkop/upgrade-recovery/state");
assert(index(saved, "native\n1\nrust-x\nxrust\n0.0.46-r1\n") >= 0,
    "real prepare did not persist exact old and replacement IDs");
UC
} > "$work/prepare-args.uc"
cat > "$arg_root/package-init" <<'SH'
#!/bin/sh
exit 0
SH
chmod 700 "$arg_root/package-init"
FORKOP_PACKAGE_RECOVERY_ROOT="$arg_root" ucode "$work/prepare-args.uc" "$root_repo" "$arg_root"

for variant in apk:native:rust-x apk:native:xrust opkg:native:rust-x opkg:native:xrust \
               apk:legacy:rust-x opkg:legacy:rust-x; do
    manager="${variant%%:*}"
    mode="${variant#*:}"
    mode="${mode%:*}"
    old_core="${variant##*:}"
    root="$work/$manager-$mode-$old_core"
    export FORKOP_PACKAGE_RECOVERY_ROOT="$root"
    export FORKOP_TEST_CORE_PACKAGE="$old_core"
    state="$root/etc/forkop/upgrade-recovery"
    boot="$root/etc/rc.d/S98forkop-upgrade-recovery"
    mkdir -p "$root/etc/config" "$root/etc/init.d" "$root/usr/bin" "$root/usr/lib/rust-x" "$root/packages" "$root/staged"
    cat > "$root/etc/init.d/forkop" <<'SH'
#!/bin/sh
root="$FORKOP_PACKAGE_RECOVERY_ROOT"
case "$1" in
    enabled) [ -f "$root/enabled" ] ;;
    enable) touch "$root/enabled" ;;
    disable) rm -f "$root/enabled" ;;
    start) touch "$root/started" ;;
    status) [ "${FORCE_UNREADY:-0}" = 0 ] && [ -f "$root/started" ] ;;
esac
SH
    cat > "$root/usr/bin/xrust" <<'SH'
#!/bin/sh
version="$(cat "$FORKOP_PACKAGE_RECOVERY_ROOT/packages/$FORKOP_TEST_CORE_PACKAGE")"
printf 'xrust version %s\n' "${version%-*}"
SH
    cat > "$root/usr/lib/rust-x/sing-box" <<'SH'
#!/bin/sh
version="$(cat "$FORKOP_PACKAGE_RECOVERY_ROOT/packages/rust-x")"
printf 'sing-box version 1.14.2-rust-x.%s\n' "${version%-*}"
SH
    chmod 700 "$root/etc/init.d/forkop" "$root/usr/bin/xrust" "$root/usr/lib/rust-x/sing-box"
    printf 'previous user settings\n' > "$root/etc/config/forkop"
    tar -czf "$root/configuration.tar.gz" -C "$root/etc/config" forkop
    ext=ipk core=0.0.45-1
    replacement_core=0.0.46-1 foreign_core=0.0.47-1
    if [ "$manager" = apk ]; then
        ext=apk core=0.0.45-r1 replacement_core=0.0.46-r1 foreign_core=0.0.47-r2
    fi
    new_core=rust-x
    [ "$old_core" != rust-x ] || new_core=xrust
    printf '%s\n' "$core" > "$root/packages/$old_core"
    for name in "$old_core" luci-app-forkop forkop; do
        if [ "$mode:$name" = native:luci-app-forkop ]; then continue; fi
        case "$name" in "$old_core") version="$core" ;; *) version=3.0.0 ;; esac
        archive="$root/staged/$name.$ext"
        printf '%s %s\n' "$name" "$version" > "$archive"
        printf '%s\t%s\t%s\n' "$name" "$version" "$archive"
    done > "$root/plan"
    mkdir -p "$root/tmp/forkop-upgrade-recovery.lock"
    if [ "$mode" = native ]; then
        sh "$recovery" prepare "$manager" 1 "$core" "$root/configuration.tar.gz" "$root/etc/init.d/forkop" "$root/plan" "$mode" 1 "$new_core" "$replacement_core"
    else
        sh "$recovery" prepare "$manager" 1 "$core" "$root/configuration.tar.gz" "$root/etc/init.d/forkop" "$root/plan" "$mode" 1
    fi
    [ -L "$boot" ]
    # Simulate a discarded RAM stage and a mixed, interrupted package set.
    rm -rf "$root/staged"
    printf 'updated user settings\n' > "$root/etc/config/forkop"
    echo 3.0.1 > "$root/packages/forkop"
    echo 3.0.1 > "$root/packages/luci-i18n-forkop-ru"
    echo 3.0.1 > "$root/packages/luci-app-forkop"
    touch "$root/enabled"

    if [ "$manager" = apk ] && [ "$mode" = native ]; then
        "$boot" verify-preinst 3.0.0 "$core" "$old_core"
        if "$boot" verify-preinst 3.0.0 "$core" "$new_core"; then exit 1; fi
        if "$boot" verify-preinst 3.0.1 "$core"; then exit 1; fi
        cp "$state/state" "$root/state-original"
        # Four- and five-line journals predate the second possible ID.
        versions=6
        if [ "$old_core" = rust-x ]; then versions="4 5 6"; fi
        for state_lines in $versions; do
            head -n "$state_lines" "$root/state-original" > "$state/state"
            (cd "$state" && sha256sum state plan configuration.tar.gz package-init ./*."$ext" > SHA256SUMS)
            "$boot" verify-preinst 3.0.0 "$core" "$old_core"
        done
        cp "$root/state-original" "$state/state"
        (cd "$state" && sha256sum state plan configuration.tar.gz package-init ./*."$ext" > SHA256SUMS)
        # A legacy six-line record lacks replacement identity and must not
        # remove a package installed independently after the interruption.
        head -n 6 "$root/state-original" > "$state/state"
        (cd "$state" && sha256sum state plan configuration.tar.gz package-init ./*."$ext" > SHA256SUMS)
        rm "$root/packages/$old_core"
        echo "$replacement_core" > "$root/packages/$new_core"
        touch "$root/enabled"
        if "$boot" boot; then echo 'Legacy journal removed an unrecorded core ID' >&2; exit 1; fi
        grep -Fxq 'updated user settings' "$root/etc/config/forkop"
        [ "$(cat "$root/packages/$new_core")" = "$replacement_core" ] || exit 1
        [ ! -e "$root/install-order" ] || { echo 'Legacy journal began package restore before rejecting an unrecorded ID' >&2; exit 1; }
        rm "$root/packages/$new_core"
        cp "$root/state-original" "$state/state"
        (cd "$state" && sha256sum state plan configuration.tar.gz package-init ./*."$ext" > SHA256SUMS)
        printf '%s\n' "$core" > "$root/packages/$old_core"
        cp "$state/$old_core.$ext" "$root/original-package"
        echo 'corrupted' >> "$state/$old_core.$ext"
        if "$boot" boot; then
            echo 'A corrupt recovery archive was accepted' >&2
            exit 1
        fi
        [ -L "$boot" ] && [ ! -e "$root/install-order" ]
        cp "$root/original-package" "$state/$old_core.$ext"
        touch "$root/enabled"
    fi
    if [ "$mode" = native ]; then
        # A foreign version must be retained, while the exact journaled rename
        # can be removed after the old package has already been deleted.
        echo "$replacement_core" > "$root/packages/$new_core"
        if "$boot" boot; then echo 'Dual core IDs accepted during recovery' >&2; exit 1; fi
        grep -Fxq 'updated user settings' "$root/etc/config/forkop"
        [ -s "$root/packages/$new_core" ] && [ -s "$root/packages/$old_core" ] || exit 1
        echo "$foreign_core" > "$root/packages/$new_core"
        rm "$root/packages/$old_core"
        if "$boot" boot; then echo 'Unjournaled replacement version accepted' >&2; exit 1; fi
        grep -Fxq 'updated user settings' "$root/etc/config/forkop"
        [ "$(cat "$root/packages/$new_core")" = "$foreign_core" ] || exit 1
        echo "$replacement_core" > "$root/packages/$new_core"
        touch "$root/enabled"
    else
        # Read an older, five-field recovery journal.
        sed -i '6d' "$state/state"
        (cd "$state" && sha256sum state plan configuration.tar.gz package-init ./*."$ext" > SHA256SUMS)
    fi
    if FAIL_PACKAGE=forkop "$boot" boot; then
        echo 'A partial restore must leave boot recovery armed' >&2
        exit 1
    fi
    [ -L "$boot" ] && [ ! -e "$root/enabled" ]
    if [ "$mode" = native ]; then [ ! -e "$root/packages/$new_core" ] || exit 1; fi
    if FORCE_UNREADY=1 FORKOP_UPGRADE_RECOVERY_WAIT_SECONDS=0 "$boot" boot; then
        echo 'Unready runtime must not commit the recovery journal' >&2
        exit 1
    fi
    [ -L "$boot" ]
    for package in "$old_core" forkop; do [ -s "$state/$package.$ext" ]; done
    : > "$root/install-order"
    "$boot" boot
    [ ! -L "$boot" ] && [ ! -e "$state" ]
    [ -f "$root/enabled" ] && [ -f "$root/started" ]
    [ ! -e "$root/packages/luci-i18n-forkop-ru" ]
    grep -Fxq 'previous user settings' "$root/etc/config/forkop"
    if [ "$mode" = native ]; then
        [ ! -f "$root/packages/luci-app-forkop" ]
        printf '%s\n' "$old_core" forkop | cmp "$root/install-order" -
    else
        printf '%s\n' "$old_core" luci-app-forkop forkop | cmp "$root/install-order" -
    fi
done
echo 'Interrupted Forkop package recovery passed for APK and IPK'

# The old backend may have already rolled back successfully. Verify the
# existing state without re-installing packages or writing configuration.
for manager in apk opkg; do
    root="$work/$manager-legacy-rust-x"
    export FORKOP_TEST_CORE_PACKAGE=rust-x
    export FORKOP_PACKAGE_RECOVERY_ROOT="$root"
    state="$root/etc/forkop/upgrade-recovery"
    boot="$root/etc/rc.d/S98forkop-upgrade-recovery"
    core="$(cat "$root/packages/rust-x")"
    mkdir -p "$root/staged"
    while IFS="$(printf '\t')" read -r name version archive; do
        printf '%s %s\n' "$name" "$version" > "$archive"
    done < "$root/plan"
    cat > "$root/usr/bin/forkop" <<'SH'
#!/bin/sh
cat "$FORKOP_PACKAGE_RECOVERY_ROOT/status"
SH
    chmod 700 "$root/usr/bin/forkop"
    sh "$recovery" prepare "$manager" 1 "$core" "$root/configuration.tar.gz" "$root/etc/init.d/forkop" "$root/plan" legacy 1
    echo '1:0' > "$root/status"
    if "$boot" commit-restored; then exit 1; fi
    [ -L "$boot" ]
    echo '1:1' > "$root/status"
    echo changed > "$root/etc/config/forkop"
    if "$boot" commit-restored; then exit 1; fi
    [ -L "$boot" ]
    tar -xOzf "$root/configuration.tar.gz" forkop > "$root/etc/config/forkop"
    echo 3.0.1 > "$root/packages/luci-app-forkop"
    if "$boot" commit-restored; then exit 1; fi
    [ -L "$boot" ]
    echo 3.0.0 > "$root/packages/luci-app-forkop"
    : > "$root/install-order"
    "$boot" commit-restored
    [ ! -L "$boot" ] && [ ! -e "$state" ] && [ ! -s "$root/install-order" ]
done
echo 'Verified in-process rollback clears boot recovery without replay (APK and IPK)'
