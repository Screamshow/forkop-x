#!/bin/sh
# Source once before creating test namespaces. Only namespaces registered here are cleaned up.
owned_netns=""
netns_identity() {
    ucode -e 'let s = require("fs").stat(ARGV[0]);
        if (!s) exit(1);
        print(s.dev.major, ":", s.dev.minor, ":", s.inode);' "$1"
}
add_test_netns() {
    local name="$1" identity
    ip netns add "$name" || return 1
    identity=$(netns_identity "/var/run/netns/$name") || {
        ip netns del "$name"
        return 1
    }
    owned_netns="$name=$identity $owned_netns"
}
signal_test_pid() {
    local pid="$1" signal="$2" identity="$3" current
    case "$pid" in ''|0*|*[!0-9]*) return 0 ;; esac
    current=$(netns_identity "/proc/$pid/ns/net" 2>/dev/null) || return 0
    if [ "$current" = "$identity" ]; then kill -"$signal" "$pid" 2>/dev/null || true; fi
}
stop_test_netns() {
    local name="$1" identity="$2" signal attempt pids pid empty=0
    # Keep the name available while draining socat listeners and their children.
    for signal in TERM KILL; do
        for attempt in 1 2 3 4 5; do
            [ "$(netns_identity "/var/run/netns/$name" 2>/dev/null)" = "$identity" ] || return 1
            pids=$(ip netns pids "$name") || return 1
            if [ -z "$pids" ]; then
                if [ "$empty" = 1 ]; then
                    [ "$(netns_identity "/var/run/netns/$name" 2>/dev/null)" = "$identity" ] || return 1
                    ip netns del "$name"
                    return $?
                fi
                empty=1
            else
                empty=0
                for pid in $pids; do signal_test_pid "$pid" "$signal" "$identity"; done
            fi
            sleep 1
        done
    done
    return 1
}
cleanup() {
    local status=$? entry
    trap - EXIT
    trap '' HUP INT TERM
    for entry in $owned_netns; do
        if ! stop_test_netns "${entry%%=*}" "${entry#*=}"; then
            echo "FAIL: could not safely drain or remove test namespace ${entry%%=*}" >&2
            [ "$status" -ne 0 ] || status=1
        fi
    done
    if command -v cleanup_test_files >/dev/null 2>&1; then cleanup_test_files || status=1; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
