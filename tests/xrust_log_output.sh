#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
LIB="$ROOT/forkop/files/usr/lib"
grep -Fq 'Configuring dnsmasq to forward DNS to Xrust' "$LIB/dns/apply.uc"
grep -Fq 'dnsmasq already points to Xrust' "$LIB/dns/apply.uc"
grep -Fq 'Xrust status' "$LIB/diagnostics/runtime.uc"
for phase in xrust-service-configure xrust-config; do
    grep -Fq "start_phase_failed(\"$phase\", status)" "$LIB/service/lifecycle.uc"
done
if grep -Ei 'start_phase_failed\("[^"]*sing-?box' "$LIB/service/lifecycle.uc"; then exit 1; fi
if grep -Ei '(fail "|warn\("|msg "|core_label="|^  - ).*sing-?box' "$ROOT/install.sh"; then exit 1; fi
if grep -iq 'print(.*sing-box' "$ROOT/forkop/files/usr/bin/forkop"; then exit 1; fi

logs() {
    ucode -L "$LIB" "$LIB/diagnostics/status.uc" "$@" <<'EOF'
xrust[12]: UDP is not supported by outbound: old
user.notice forkop: Starting Forkop
daemon.info sing-box[13]: unrelated
daemon.warn xrust[14]: UDP is not supported by outbound: http
daemon.warn xrust[14]: UDP is not supported by outbound: http
daemon.info xrust[14]: ready
EOF
}

for mode in forkop-logs matching-log-tail; do
    result="$(logs "$mode" xrust 100)"
    [ "$(printf '%s\n' "$result" | grep -c 'Xrust does not support UDP')" = 1 ]
    case "$result" in
        *sing-box*|*"UDP is not supported by outbound:"*) exit 1 ;;
    esac
    printf '%s\n' "$result" | grep -Fxq 'daemon.info xrust[14]: ready'
done
[ "$(logs matching-log-tail xrust 1)" = 'daemon.info xrust[14]: ready' ]
echo 'Xrust log output checks passed'
