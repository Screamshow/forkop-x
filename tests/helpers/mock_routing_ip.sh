#!/bin/sh
# OpenWrt prefers an absolute ip-full path. PATH alone cannot isolate route
# tests there. Bind a private copy to the mock and fail closed on API changes.
mock_routing_ip() {
    local source="$1" dir="$2"
    test -x "$dir/bin/ip" || return 1
    export FORKOP_MOCK_IP="$dir/bin/ip"
    sed 's|^const ROUTING_IP = .*;$|const ROUTING_IP = getenv("FORKOP_MOCK_IP");|' \
        "$source" > "$dir/apply.uc" || return 1
    grep -Fxq 'const ROUTING_IP = getenv("FORKOP_MOCK_IP");' "$dir/apply.uc" || return 1
    if grep -Fq '/usr/libexec/ip-full' "$dir/apply.uc"; then return 1; fi
    NFT_UC="$dir/apply.uc"
}
