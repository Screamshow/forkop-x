#!/bin/sh
set -eu
[ "${FORKOP_TEST_VM:-}" = 1 ] || exit 1
ubus call system board | grep -qi VMware
/etc/init.d/forkop running
/etc/init.d/forkop-xrust running
[ "$(uci -q get 'dhcp.@dnsmasq[0].server')" = 127.0.0.42 ]
[ -n "$(uci -q get 'dhcp.@dnsmasq[0].forkop_dns_transaction_id')" ]
[ ! -e /tmp/xrust/ruleset-cache/guard.json ] || { echo 'Guarded recovery requires a separate fixture'; exit 1; }
lib=${FORKOP_LIB:-/usr/lib/forkop}
remaining=60
while [ ! -s /var/run/forkop/watchdog.ready ] && [ "$remaining" -gt 0 ]; do
    sleep 1
    remaining=$((remaining - 1))
done
test -s /var/run/forkop/watchdog.ready
FORKOP_WATCHDOG_GRACE_SECONDS=0 FORKOP_WATCHDOG_INTERVAL_SECONDS=1 FORKOP_WATCHDOG_FAILURE_SECONDS=2 \
    ucode -L "$lib" "$lib/service/watchdog.uc" &
watchdog_pid=$!
restore() {
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    /etc/init.d/forkop restart
}
trap restore EXIT
/etc/init.d/forkop-xrust stop
remaining=20
while [ -s /var/run/forkop/watchdog.ready ] && [ "$remaining" -gt 0 ]; do
    sleep 1
    remaining=$((remaining - 1))
done
test ! -s /var/run/forkop/watchdog.ready
# Wait for the rest of stop_main to finish its dnsmasq restoration.
sleep 6
dns_config=$(uci -q show 'dhcp.@dnsmasq[0]')
[ -n "$dns_config" ]
if printf '%s\n' "$dns_config" | grep -Eq '\.server=.*127\.0\.0\.42|\.forkop_dns_transaction_id='; then
    echo 'FAIL: dnsmasq still points at stopped Xrust' >&2
    exit 1
fi
/etc/init.d/dnsmasq running
# Query a local host record. CHAOS version queries may be disabled.
dig @127.0.0.1 localhost. A +time=2 +tries=2 +short | grep -Fxq '127.0.0.1'
echo 'PASS: real runtime outage stops Forkop and restores dnsmasq DNS'
