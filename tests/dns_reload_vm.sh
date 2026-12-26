#!/bin/sh
# FORKOP_TEST_VM=1 FORKOP_LIB=$PWD/forkop/files/usr/lib sh tests/dns_reload_vm.sh
# On an existing OpenWrt VM, temporarily change DHCP UCI and wrap dnsmasq init.
set -eu
umask 077
[ "${FORKOP_TEST_VM:-}" = 1 ] || { echo 'Set FORKOP_TEST_VM=1 on a test VM' >&2; exit 1; }
ubus call system board | grep -qi VMware || { echo 'VMware VM required' >&2; exit 1; }
lib=${FORKOP_LIB:-/usr/lib/forkop}
init=/etc/init.d/dnsmasq
dhcp=/etc/config/dhcp
command -v dig >/dev/null
test -f "$init"
test ! -L "$init"
"$init" running
[ -z "$(uci changes dhcp)" ] || { echo 'Commit or revert pending DHCP UCI changes before the test' >&2; exit 1; }
ucode -L "$lib" -e 'let m=require("dns.reload"); if (!m.plan() || !m.process_map() || !m.service_instances()) exit(1);'

work=$(mktemp -d /tmp/forkop-dns-reload-test.XXXXXX)
probe="dhcp.forkop_probe_${work##*.}"
modified=0
wrapped=0
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
service_state() {
    for name in dnsmasq forkop; do
        if "/etc/init.d/$name" running >/dev/null 2>&1; then echo "$name running"; else echo "$name stopped"; fi
        if "/etc/init.d/$name" enabled; then echo "$name enabled"; else echo "$name disabled"; fi
    done
}
dns_probe() {
    dig @127.0.0.1 -p "$1" version.bind TXT CH +norecurse +time=1 +tries=1 +noall +comments |
        grep -Eq 'status: (NOERROR|REFUSED|NXDOMAIN|NOTIMP),'
}
apply() {
    ucode -L "$lib" -e '
        let m = require("dns.reload");
        let start = clock(true);
        let ok = m.apply(ARGV[0]);
        let end = clock(true);
        printf("DNS_APPLY ok=%J elapsed=%.3f\n", ok,
            end[0] - start[0] + (end[1] - start[1]) / 1000000000.0);
        exit(ok ? 0 : 1);
    ' "$init"
}
restore_init() {
    cp -p "$work/dnsmasq" "$init" && cmp "$work/dnsmasq" "$init"
}
finish() {
    rc=$?
    trap - EXIT INT TERM
    if [ "$modified" = 1 ]; then
        if [ -n "$(uci changes dhcp)" ]; then uci revert dhcp; fi
        if ! restore_init ||
            ! cp -p "$work/dhcp.before" "$dhcp" ||
            ! apply ||
            ! dns_probe 53; then
            echo "DNS restoration failed. Backup and logs retained at $work" >&2
            exit 1
        fi
        service_state > "$work/services.after"
        if ! cmp "$work/services.before" "$work/services.after" ||
            ! cmp "$work/dhcp.before" "$dhcp"; then
            echo "Service state or DHCP configuration differs after restoration. Evidence at $work" >&2
            exit 1
        fi
        echo 'Original DHCP configuration, dnsmasq init and service state restored'
    fi
    if [ "$rc" != 0 ] && [ -f "$work/calls" ]; then cat "$work/calls" >&2; fi
    rm -rf "$work"
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -p "$dhcp" "$work/dhcp.before"
cp -p "$init" "$work/dnsmasq"
service_state > "$work/services.before"
dns_probe 53 || fail 'initial DNS listener is unavailable'
if dns_probe 1053; then fail 'test port 1053 already answers DNS'; fi
if uci -q get "$probe" >/dev/null; then fail 'test UCI section already exists'; fi

modified=1
uci set 'dhcp.@dnsmasq[0].dhcpscript=/bin/true'
uci commit dhcp
apply
ucode -L "$lib" -e '
    let m = require("dns.reload");
    let processes = m.process_map();
    if (!processes || !length(keys(processes))) die("Ambiguous DNS process ownership\n");
'
echo 'PASS: dnsmasq reload with DHCP script helper'

uci set 'dhcp.@dnsmasq[0].cachesize=117'
uci commit dhcp
apply
echo 'PASS: changed DNS configuration'

uci set "$probe=dnsmasq"
uci set "$probe.port=1053"
uci set "$probe.listen_address=127.0.0.1"
uci set "$probe.noresolv=1"
uci set "$probe.localuse=0"
uci set "$probe.cachesize=118"
uci add_list "$probe.server=127.0.0.42"
uci commit dhcp
apply
dns_probe 1053
echo 'PASS: secondary dnsmasq instance serves DNS on custom port'

uci set "$probe.port=0"
uci commit dhcp
apply
if dns_probe 1053; then fail 'port-zero instance retained its DNS listener'; fi
echo 'PASS: port-zero instance accepted without a DNS listener'

uci set "$probe.disabled=1"
uci commit dhcp
apply
echo 'PASS: disabled dnsmasq instance accepted'

{
    printf '#!/bin/sh\nwork=%s\n' "$work"
    cat <<'SH'
set -eu
printf '%s\n' "$1" >> "$work/calls"
mode=$(cat "$work/mode")
case "$mode:$1" in
    noop:reload|noopboth:reload|noopboth:restart) exit 0 ;;
    error:reload|failboth:reload|failboth:restart) exit 1 ;;
    stop:reload) exec "$work/dnsmasq" stop ;;
esac
exec "$work/dnsmasq" "$@"
SH
} > "$work/dnsmasq-wrapper"
cache_size=118
for mode in error noop stop; do
    echo "$mode" > "$work/mode"
    : > "$work/calls"
    if [ "$wrapped" = 0 ]; then
        cat "$work/dnsmasq-wrapper" > "$init"
        wrapped=1
    fi
    cache_size=$((cache_size + 1))
    uci set "dhcp.@dnsmasq[0].cachesize=$cache_size"
    uci commit dhcp
    apply
    grep -qx reload "$work/calls"
    grep -qx restart "$work/calls"
    echo "PASS: restart fallback after reload $mode"
done

echo failboth > "$work/mode"
uci set 'dhcp.@dnsmasq[0].cachesize=122'
uci commit dhcp
if apply; then fail 'both commands failed but the DNS change was accepted'; fi
echo 'PASS: failed reload and restart rejected'
echo noopboth > "$work/mode"
if apply; then fail 'neither command applied the desired configuration'; fi
echo 'PASS: both readiness timeouts rejected'
restore_init
apply
echo 'PASS: dnsmasq recovered after faulty init commands'
