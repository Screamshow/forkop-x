#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="$ROOT/forkop/files/usr/lib/tailscale"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT
export TEST_ROOT REAL_UCODE
REAL_UCODE=$(command -v ucode)
state="$TEST_ROOT/etc/forkop-tailscale"
runtime="$TEST_ROOT/var/run/forkop/ui-state"
ports="$state/local-ports"
batch="$TEST_ROOT/last.nft"
mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/tmp" "$state" "$runtime" \
    "$TEST_ROOT/sys/class/net/"{br-lan,forkop-tslan} "$TEST_ROOT/proc/sys/net/ipv4"
printf '1\n' > "$TEST_ROOT/proc/sys/net/ipv4/ip_forward"
printf '{"device":"br-lan","routes":["192.168.1.0/24"]}\n' > "$state/lan.json"
printf 'tcp:22\n' > "$ports"
printf 'old signature\n' > "$runtime/tailscale-lan-owned"

# Keep the production helper's control flow and redirect its filesystem paths.
sed "s:/var/:$TEST_ROOT/var/:g; s:/etc/:$TEST_ROOT/etc/:g; s:/proc/:$TEST_ROOT/proc/:g;
     s:/sys/class/:$TEST_ROOT/sys/class/:g; s:/tmp/forkop-ts-lan\.:$TEST_ROOT/tmp/forkop-ts-lan.:g;
     s:/usr/libexec/ip-full:$TEST_ROOT/bin/ip:" "$LIB/lan.sh" > "$TEST_ROOT/lan.sh"
chmod +x "$TEST_ROOT/lan.sh"

cat > "$TEST_ROOT/bin/ip" <<'SH'
#!/bin/sh
case "$*" in
    '-o -4 addr show dev br-lan scope global')
        if [ -f "$TEST_ROOT/address-error" ]; then
            rm "$TEST_ROOT/address-error"
            echo 'injected address lookup failure' >&2
            exit 1
        fi
        cat "$TEST_ROOT/address"
        ;;
    '-4 route show table 52743') echo '100.64.0.0/10 dev forkop-tslan';;
    '-6 route show table 52743') echo 'fd7a:115c:a1e0::/48 dev forkop-tslan';;
    '-4 rule show'|'-6 rule show') echo '104: from all fwmark 0x880000/0xff0000 lookup 52743';;
    *) exit 99;;
esac
SH
cat > "$TEST_ROOT/bin/nft" <<'SH'
#!/bin/sh
case "$*" in
    '-j list table inet forkop_native_tailscale')
        echo '{"nftables":[{"set":{"name":"egress","elem":["br-lan"]}},{"set":{"name":"lan_egress","elem":["br-lan"]}},{"set":{"name":"exit_ingress"}}]}'
        ;;
    'list chain inet forkop_native_tailscale guard_exit_icmp') exit 1;;
    'list chain inet fw4 forkop_native_ts_input') cat "$TEST_ROOT/input-chain";;
    'list table inet forkop_native_tailscale'|'list chain inet '*)
        echo 'comment "forkop-native-tailscale"' ;;
    '-f '*) cp "$2" "$TEST_ROOT/last.nft"; cat "$2" >> "$TEST_ROOT/batches.nft";;
    'get element inet '*|'flush chain inet '*|'delete chain inet '*) exit 1;;
    *) exit 99;;
esac
SH
printf '#!/bin/sh\necho br-lan\n' > "$TEST_ROOT/bin/jsonfilter"
cat > "$TEST_ROOT/bin/ucode" <<'SH'
#!/bin/sh
if [ "$*" = '/usr/lib/forkop/core/constants.uc shell-env' ]; then
    printf 'NFT_TABLE_NAME=ForkopTable\nNFT_INTERFACE_SET_NAME=ifaces\nNFT_FAKEIP_MARK=0x80000\nSB_TPROXY_INBOUND_PORT=1602\n'
else
    exec "$REAL_UCODE" "$@"
fi
SH
chmod +x "$TEST_ROOT/bin/"*
export PATH="$TEST_ROOT/bin:$PATH"

{
    cat <<'UC'
let fs = require('fs');
const root = getenv('TEST_ROOT');
const STATE = root + '/etc/forkop-tailscale';
const DIR = root + '/var/run/forkop/ui-state';
const LAN_CONFIG = STATE + '/lan.json';
const LOCAL_PORTS = STATE + '/local-ports';
UC
    sed -n '/^function native_flag_write(/,/^}/p; /^function change_local_ports(/,/^}/p' "$LIB/action.uc" |
        sed "s:/usr/lib/forkop/tailscale/lan.sh:$TEST_ROOT/lan.sh:; s:/sys/class/net/:$TEST_ROOT/sys/class/net/:;"
    printf '%s\n' 'print(sprintf("%J\n", change_local_ports(ARGV)));'
} > "$TEST_ROOT/ports.uc"

helper() { "$TEST_ROOT/lan.sh" "$1"; }
save() { ucode "$TEST_ROOT/ports.uc" "$@"; }
address() { printf '2: br-lan    inet %s/24 scope global br-lan\n' "$1" > "$TEST_ROOT/address"; }
address 192.168.1.1
printf 'drop\n' > "$TEST_ROOT/input-chain"
[[ $(helper setup-status) == 'lan=1 exit=0' ]]
grep -q 'ip daddr { 192.168.1.1 } tcp dport { 22 } accept' "$batch"

# The jump and saved signature survive a partial reset of the input chain.
rm "$batch"
[[ $(helper setup-status) == 'lan=1 exit=0' ]]
grep -q 'ip daddr { 192.168.1.1 } tcp dport { 22 } accept' "$batch"
grep -Fxq 'add rule inet fw4 forkop_native_ts_input drop' "$batch"
: > "$TEST_ROOT/input-chain"
touch "$TEST_ROOT/address-error"
[[ $(helper setup-status) == 'lan=1 exit=0' ]]
grep -Fxq 'add rule inet fw4 forkop_native_ts_input drop' "$batch"
[[ $(cat "$batch") != *'dport'* ]]
printf 'drop\n' > "$TEST_ROOT/input-chain"

# A failed lookup exits before replacing the rules or their saved signature.
cp "$runtime/tailscale-lan-owned" "$TEST_ROOT/signature"
cp "$TEST_ROOT/batches.nft" "$TEST_ROOT/before.nft"
touch "$TEST_ROOT/address-error"
printf 'tcp:2222\n' > "$ports"
if helper setup-lan; then
    echo 'address lookup failed but the helper reported success' >&2
    exit 1
fi
cmp "$runtime/tailscale-lan-owned" "$TEST_ROOT/signature"
cmp "$TEST_ROOT/batches.nft" "$TEST_ROOT/before.nft"
printf 'tcp:22\n' > "$ports"

# The periodic helper keeps known-good port rules and reports forwarding ready.
touch "$TEST_ROOT/address-error"
[[ $(helper setup-status) == 'lan=1 exit=0' ]]
cmp "$runtime/tailscale-lan-owned" "$TEST_ROOT/signature"
cmp "$TEST_ROOT/batches.nft" "$TEST_ROOT/before.nft"

# The action reports the failure and restores its previous settings.
touch "$TEST_ROOT/address-error"
[[ $(save tcp:2222) == *'The previous setting was restored.'* ]]
[[ $(cat "$ports") == tcp:22 ]]
[[ $(cat "$TEST_ROOT/batches.nft") != *'dport { 2222 }'* ]]

# Re-saving identical values repairs missing input rules and surfaces errors.
rm "$batch"
[[ $(save tcp:22) == null ]]
grep -q 'ip daddr { 192.168.1.1 } tcp dport { 22 } accept' "$batch"
touch "$TEST_ROOT/address-error"
[[ $(save tcp:22) == *'Could not change the Tailscale ports'* ]]

# An empty successful lookup removes stale port exceptions without failing LAN forwarding.
: > "$TEST_ROOT/address"
[[ $(helper setup-status) == 'lan=1 exit=0' ]]
grep -q 'flush chain inet fw4 forkop_native_ts_input' "$batch"
[[ $(cat "$batch") != *'dport'* ]]
[[ $(save tcp:2222) == *'Не удалось определить локальную IPv4-сеть'* ]]
[[ $(cat "$ports") == tcp:22 ]]

address 192.168.1.2
[[ $(save tcp:22) == null ]]
grep -q 'ip daddr { 192.168.1.2 } tcp dport { 22 } accept' "$batch"
[[ $(save) == null ]]
[[ ! -e "$ports" ]]
[[ $(cat "$batch") != *'dport'* ]]

# Negotiate against the same route with both generations of the core.
sed -n '/^write_exit_icmp_guard() {/,/^}/p' "$LIB/lan.sh" > "$TEST_ROOT/icmp-guard.sh"
guard_plan() (
    . "$TEST_ROOT/icmp-guard.sh"
    active_exit=1
    exit_icmp_guard_ready=0
    exit_icmp_request=$1
    exit_icmp_lan_routes=192.168.1.0/24
    ip() { echo '100.64.0.0/10 dev forkop-tslan table 52743'; }
    nft() { return 1; }
    write_exit_icmp_guard
    [[ $exit_icmp_guard_ready == 1 ]]
)
guard_plan exit-icmp > "$TEST_ROOT/v1.nft"
guard_plan exit-icmp-v2 > "$TEST_ROOT/v2.nft"
grep -Fq 'ip saddr { 192.168.1.0/24 } return' "$TEST_ROOT/v1.nft"
if grep -Fq 'ip saddr { 192.168.1.0/24 } return' "$TEST_ROOT/v2.nft"; then exit 1; fi
grep -Fq 'ct state related ct direction reply ct mark' "$TEST_ROOT/v2.nft"
grep -Fq 'icmp type destination-unreachable icmp code 4 drop' "$TEST_ROOT/v2.nft"
grep -Fq 'icmp type time-exceeded icmp code 0 drop' "$TEST_ROOT/v2.nft"
printf 'Tailscale port apply, rollback and recovery passed\n'
