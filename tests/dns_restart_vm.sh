#!/bin/sh
# On an existing OpenWrt VM with Forkop active and youtube.com on FakeIP DNS:
# FORKOP_TEST_VM=1 FORKOP_LIB=$PWD/forkop/files/usr/lib sh tests/dns_restart_vm.sh youtube.com
set -eu
umask 077
[ "${FORKOP_TEST_VM:-}" = 1 ] || { echo 'Set FORKOP_TEST_VM=1 on a test VM' >&2; exit 1; }
ubus call system board | grep -qi VMware || { echo 'VMware VM required' >&2; exit 1; }
bin=/usr/bin/forkop
lib=${FORKOP_LIB:-/usr/lib/forkop}
init=/etc/init.d/forkop
domain=${1:-youtube.com}
. "$(dirname "$0")/helpers/runtime_idle.sh"
command -v dig >/dev/null
test -r "$lib/service/lifecycle.uc"
"$init" running
/etc/init.d/forkop-xrust running
[ -z "$(uci changes forkop)" ] && [ -z "$(uci changes dhcp)" ] || {
    echo 'Commit or revert pending Forkop and DHCP UCI changes before the test' >&2
    exit 1
}
dns_value() { uci -q get "dhcp.@dnsmasq[0].$1" || true; }
managed_dns_active() {
    [ "$(dns_value server)" = 127.0.0.42 ] &&
        [ "$(dns_value noresolv)" = 1 ] &&
        [ -n "$(dns_value forkop_dns_transaction_id)" ]
}
fake_ip_reply() { dig @127.0.0.1 "$domain" A +short +time=2 +tries=1 | grep -Eq '^198\.(18|19)\.[0-9]+\.[0-9]+$'; }
forkop() { FORKOP_LIB="$lib" "$bin" "$@"; }
runtime_ready() {
    "$init" status >/dev/null 2>&1 && /etc/init.d/forkop-xrust running &&
        managed_dns_active && fake_ip_reply
}
wait_for_dns_runtime() {
    local stage=$1 remaining=45
    while [ "$remaining" -gt 0 ]; do
        if runtime_ready; then return 0; fi
        remaining=$((remaining - 1))
        sleep 1
    done
    printf 'FAIL: %s did not restore Forkop, Xrust and FakeIP DNS for %s\n' "$stage" "$domain" >&2
    dns_runtime_status
    return 1
}
dns_runtime_status() {
    "$init" status >&2 || true
    /etc/init.d/forkop-xrust status >&2 || true
    printf 'dnsmasq upstream=%s noresolv=%s transaction=%s\n' \
        "$(dns_value server)" "$(dns_value noresolv)" "$(dns_value forkop_dns_transaction_id)" >&2
    dig @127.0.0.1 "$domain" A +short +time=2 +tries=1 >&2 || true
    if [ -f /var/run/forkop/start.failure ]; then
        printf 'Forkop startup failure: %s\n' "$(cat /var/run/forkop/start.failure)" >&2
    fi
}
start_and_wait() {
    local stage=$1
    if ! "$init" start > "$work/$stage.log" 2>&1; then
        echo "FAIL: $stage start command exited with an error" >&2
        dns_runtime_status
        return 1
    fi
    wait_for_dns_runtime "$stage"
}
managed_dns_active
fake_ip_reply || { echo "No FakeIP answer for $domain in the initial configuration" >&2; exit 1; }

work=$(mktemp -d /tmp/forkop-dns-restart-test.XXXXXX)
worker=
modified=0
was_enabled=0
if "$init" enabled; then was_enabled=1; fi
restore_configs() {
    if cmp -s "$work/original/dhcp" /etc/config/dhcp &&
        cmp -s "$work/original/forkop" /etc/config/forkop; then
        return 0
    fi
    # Compare complete UCI values before restoring the original files. A clean
    # stop and start renews the DNS transaction ID and can reorder options.
    ucode -e '
        let uci = require("uci");
        function normalized(dir, name, marker) {
            let cursor = uci.cursor(dir, ARGV[1], ""), sections = [];
            if (!cursor.load(name)) die("Could not read " + name + "\n");
            cursor.foreach(name, null, section => {
                let values = [];
                for (let key in sort(keys(section)))
                    if (substr(key, 0, 1) != "." && key != marker)
                        push(values, [ key, section[key] ]);
                push(sections, [ section[".type"], section[".anonymous"] ? "" : section[".name"], values ]);
            });
            return sprintf("%J", sections);
        }
        for (let name, marker in {dhcp: "forkop_dns_transaction_id", forkop: "shutdown_correctly"})
            if (normalized(ARGV[0], name, marker) != normalized("/etc/config", name, marker))
                die("UCI settings changed during the DNS restart test\n");
    ' "$work/original" "$work/deltas" || return 1
    cp -p "$work/original/dhcp" /etc/config/dhcp &&
        cp -p "$work/original/forkop" /etc/config/forkop
}
finish() {
    rc=$?
    trap - EXIT INT TERM
    if [ -n "$worker" ]; then wait "$worker" 2>/dev/null || true; fi
    if [ "$modified" = 1 ]; then
        if ! runtime_ready; then
            if ! start_and_wait restore; then
                echo "Forkop recovery failed. Evidence at $work" >&2
                exit 1
            fi
        fi
        enabled=0
        if "$init" enabled; then enabled=1; fi
        if [ "$enabled" != "$was_enabled" ] || ! restore_configs || ! runtime_ready; then
            echo "Original DNS and Forkop state could not be verified. Evidence at $work" >&2
            exit 1
        fi
        echo 'Original DNS and Forkop settings and service state restored'
    fi
    if [ "$rc" != 0 ]; then
        for log in "$work"/*.log; do
            if [ -f "$log" ]; then cat "$log" >&2; fi
        done
    fi
    rm -rf "$work"
    exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir "$work/original" "$work/deltas"
cp -p /etc/config/dhcp /etc/config/forkop "$work/original/"

check_restart() {
    label=$1
    shift
    before_pid=$(pidof dnsmasq)
    before_tx=$(dns_value forkop_dns_transaction_id)
    [ -n "$before_tx" ]
    "$@" > "$work/$label.log" 2>&1 &
    worker=$!
    bad=0
    replies=0
    retries=0
    while kill -0 "$worker" 2>/dev/null; do
        managed_dns_active || bad=1
        [ "$(dns_value forkop_dns_transaction_id)" = "$before_tx" ] || bad=1
        answer=$(dig @127.0.0.1 "$domain" A +short +time=1 +tries=1 2>/dev/null || true)
        if printf '%s\n' "$answer" | grep -Eq '^198\.(18|19)\.[0-9]+\.[0-9]+$'; then
            replies=$((replies + 1))
        else
            case "$answer" in
                ''|*'timed out'*|*'no servers could be reached'*) retries=$((retries + 1)) ;;
                *) echo "Unexpected DNS reply: $answer" >&2; bad=1 ;;
            esac
        fi
        sleep 1
    done
    wait "$worker"
    worker=
    [ "$bad" = 0 ]
    [ "$(pidof dnsmasq)" = "$before_pid" ]
    [ "$(dns_value forkop_dns_transaction_id)" = "$before_tx" ]
    managed_dns_active
    fake_ip_reply
    "$init" running
    echo "$label PASS fakeip_replies=$replies temporary_retries=$retries dnsmasq_unchanged=1"
}
modified=1
check_restart cli forkop restart
check_restart initd "$init" restart
wait_for_idle_runtime "$lib"
check_restart manual forkop manual_restart
forkop stop > "$work/stop.log" 2>&1
[ -z "$(dns_value forkop_dns_transaction_id)" ]
[ "$(dns_value server)" != 127.0.0.42 ]
echo 'PASS: explicit stop restores DNS settings'
start_and_wait start-after-stop
echo 'PASS: start after explicit stop restores FakeIP DNS'
wait_for_idle_runtime "$lib"
before_tx=$(dns_value forkop_dns_transaction_id)
marker="dns-restart-generator-${work##*.}"
logger -t forkop-dns-restart-test "$marker"
if FORKOP_LIB="$lib" FORKOP_SINGBOX_CONFIG_FAIL_PHASE=generate "$bin" restart > "$work/failure.log" 2>&1; then
    echo 'Injected startup error was accepted' >&2
    exit 1
fi
if ! logread | sed -n "/$marker/,\$p" | grep -q 'Failed to generate Xrust configuration:'; then
    echo 'FAIL: restart exited before proving that the configuration generator failed' >&2
    exit 1
fi
wait_for_dns_runtime failed-restart
[ "$(dns_value forkop_dns_transaction_id)" = "$before_tx" ]
echo 'PASS: failed restart preserves managed DNS'
start_and_wait recovery
echo 'PASS: FakeIP DNS answers after restart recovery'
