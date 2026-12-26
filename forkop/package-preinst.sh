#!/bin/sh
verify_forkop_pin() {
    [ -z "${IPKG_INSTROOT:-}" ] || return 0

    root="${FORKOP_PREINST_ROOT:-}"
    pin="@XRUST_VERSION@"
    revision="@XRUST_REVISION@"
    expected_forkop="@FORKOP_VERSION@"
    installed=
    core_id_known=0
    ambiguous_core_ids=0
    core_package="rust-x"
    if [ "@FORKOP_EDITION@" = lite ]; then
        core_package="rust-x-lite"
        core_id_known=1
    fi
    if [ -r "$root/lib/apk/db/installed" ] || { [ -z "$root" ] && command -v apk >/dev/null 2>&1; }; then
        expected_core="$pin-r$revision"
        db="$root/lib/apk/db/installed"
        rows="$(awk -F: '
            /^P:/ { package = $2 }
            /^V:/ && (package == "rust-x" || package == "xrust" || package == "rust-x-lite") {
                print package "\t" $2
            }
        ' "$db" 2>/dev/null)"
    else
        expected_core="$pin-$revision"
        db="$root/usr/lib/opkg/status"
        rows="$(awk -F '\n' '
            BEGIN { RS = "" }
            $0 ~ /(^|\n)Package: (rust-x|xrust|rust-x-lite)(\n|$)/ && /(^|\n)Status: [^\n]* installed(\n|$)/ {
                package = version = ""
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^Package: /) { package = $i; sub(/^Package: /, "", package) }
                    if ($i ~ /^Version: /) { version = $i; sub(/^Version: /, "", version) }
                }
                if (package != "" && version != "") print package "\t" version
            }
        ' "$db" 2>/dev/null)"
    fi

    if [ "$core_package" = rust-x-lite ]; then
        installed="$(printf '%s\n' "$rows" | awk -F '\t' '$1 == "rust-x-lite" { print $2 }')"
    else
        while IFS="$(printf '\t')" read -r name version; do
            case "$name" in rust-x|xrust) ;; *) continue ;; esac
            if [ "$core_id_known" = 1 ]; then
                ambiguous_core_ids=1
                installed=
                break
            fi
            core_package="$name"
            installed="$version"
            core_id_known=1
        done <<EOF
$rows
EOF
    fi

    if [ "$installed" = "$expected_core" ] &&
        banner="$("$root/usr/bin/xrust" version 2>/dev/null)" &&
        [ "$(printf '%s\n' "$banner" | head -n 1)" = "xrust version $pin" ]; then
        if [ "$core_package" = rust-x-lite ]; then
            printf '%s\n' "$banner" | grep -qx 'Edition: lite' && return 0
        else
            printf '%s\n' "$banner" | grep -qx 'Edition: lite' || return 0
        fi
    fi

    # APK may run the Forkop hook before unpacking the core in a rollback.
    # Accept only the exact pair in the checked, explicitly invoked journal.
    if [ "${FORKOP_PACKAGE_RECOVERY:-}" = 1 ] && [ "$ambiguous_core_ids" = 0 ]; then
        expected_id=
        [ "$core_id_known" != 1 ] || expected_id="$core_package"
        if "$root/etc/rc.d/S98forkop-upgrade-recovery" verify-preinst "$expected_forkop" "$expected_core" "$expected_id"; then return 0; fi
    fi

    installer="https://mirror.51343.ru/forkop/install.sh"
    [ "$core_package" != rust-x-lite ] || installer="https://mirror.51343.ru/forkop/install-lite.sh"
    printf '%s\n' "Forkop 3 requires $core_package $expected_core. Run the official Forkop installer to upgrade the packages together: $installer" >&2
    # opkg has already run the old prerm. Its abort path does not run postinst.
    if [ "${PKG_UPGRADE:-}" = 1 ] && [ "${1:-}" = upgrade ] && [ -x "$root/usr/bin/forkop" ]; then
        FORKOP_LIB="$root/usr/lib/forkop" "$root/usr/bin/forkop" package_postinst ||
            printf '%s\n' 'Could not restore the previous Forkop service. Check the Forkop log.' >&2
    fi
    return 1
}
verify_forkop_pin "$@" || exit $?

# opkg can drop an old init script's boot links while replacing the package.
# Capture the exact owned links so a failed postinst can leave them for rollback.
if [ -z "${IPKG_INSTROOT:-}" ]; then
    root="${FORKOP_PREINST_ROOT:-}"
    snapshot="$root/tmp/forkop-legacy-torrserver-links"
    service=forkop-torrserver-direct
    if [ -f "$root/etc/init.d/$service" ]; then
        temporary="$(mktemp "$snapshot.XXXXXX")" || exit 1
        for prefix in S100 K9; do
            target="$(readlink "$root/etc/rc.d/$prefix$service" 2>/dev/null)" || continue
            case "$target" in
                "../init.d/$service"|"/etc/init.d/$service")
                    printf '%s %s\n' "$prefix" "$target" >> "$temporary" || { rm -f "$temporary"; exit 1; }
                    ;;
            esac
        done
        mv -f "$temporary" "$snapshot" || { rm -f "$temporary"; exit 1; }
    else
        rm -f "$snapshot" || exit 1
    fi
fi
