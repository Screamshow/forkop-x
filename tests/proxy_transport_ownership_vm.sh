#!/bin/sh
set -eu
# Run on an existing OpenWrt VMware test VM, with this checkout's library.
G=${1:-/usr/lib/forkop/service/proxy_transport.uc}
[ "${FORKOP_TEST_VM:-}" = 1 ] || exit 1
ubus call system board | grep -qi VMware
. "$(dirname "$0")/helpers/test_netns.sh"
W=$(mktemp -d /tmp/forkop-proxy-ownership.XXXXXX)
cleanup_test_files() { rm -rf "$W"; }
N=fpo-own-$$
add_test_netns "$N"
owner_identity=$(netns_identity "/var/run/netns/$N")
ROOT="$W/ownership"
mkdir -p "$ROOT/zapret/common" "$ROOT/zapret/nfq" "$ROOT/zapret-manager-luci/state/transport-ownership"
cat > "$ROOT/zapret/common/nft.sh" <<'EOF'
nft_add_rule() {
	nft add rule inet $ZAPRET_NFT_TABLE $chain $FW_EXTRA_PRE "$@"
}
nft_insert_rule() {
	nft insert rule inet $ZAPRET_NFT_TABLE $chain $FW_EXTRA_PRE "$@"
}
EOF
printf binary > "$ROOT/zapret/nfq/nfqws"
cp "$ROOT/zapret/common/nft.sh" "$W/original-helper"
guard() {
    ip netns exec "$N" env FORKOP_ZAPRET_ROOT="$ROOT" FORKOP_PROXY_TRANSPORT_RUN_DIR="$W" ucode "$G" "$@"
}
cat > "$ROOT/zapret-manager-luci/backend.sh" <<'EOF'
ZM_FLAVOR="forkop-five-section-v1"
ZM_SCRIPT_URL="https://raw.githubusercontent.com/Screamshow/Zapret-Manager/refs/heads/main/ZapretManager_LuCI.sh"
EOF
ip netns exec "$N" nft -f - <<'EOF'
table inet zapret {
 chain postrouting { tcp dport 443 queue num 200 bypass; }
}
EOF
sha256sum "$ROOT/zapret/common/nft.sh" > "$W/foreign.before"
ip netns exec "$N" nft -s list table inet zapret > "$W/foreign.rules.before"
guard prepare
sha256sum -c "$W/foreign.before"
ip netns exec "$N" nft -s list table inet zapret > "$W/foreign.rules.after"
cmp "$W/foreign.rules.before" "$W/foreign.rules.after"
echo FOREIGN_FILES_AND_RULES_UNCHANGED
b=$(sha256sum "$ROOT/zapret/nfq/nfqws" | cut -d' ' -f1)
h=$(sha256sum "$ROOT/zapret/common/nft.sh" | cut -d' ' -f1)
printf '{"schema":1,"owner":"forkop-zms-v1","component":"zapret","binary_sha256":"%s","helper_sha256":"%s"}\n' "$b" "$h" > "$ROOT/zapret-manager-luci/state/transport-ownership/zapret.json"
guard prepare
grep -q FORKOP_NFQ_GUARD "$ROOT/zapret/common/nft.sh"
ip netns exec "$N" nft list table inet zapret | grep -q 'ct mark & 0x02000000'
guard prepare
echo OWNED_GUARD_IDEMPOTENT

hold_present() { ip netns exec "$N" nft list table inet forkop_proxy_transport | grep -q 'upgrade hold'; }
guard hold "$$"
guard recover
guard prepare
hold_present
if guard remove; then echo 'Active upgrade allowed removal' >&2; exit 1; fi
guard release "$$"
guard release "$$"
if hold_present; then echo 'Release did not clear the hold' >&2; exit 1; fi

ip netns exec "$N" sleep 60 &
job=$!
guard hold "$job"
if guard hold "$$"; then echo 'Concurrent owner stole the hold' >&2; exit 1; fi
if guard release "$$"; then echo 'Concurrent owner released the hold' >&2; exit 1; fi
receipt="$ROOT/zapret-manager-luci/state/transport-ownership/zapret.json"
mv "$receipt" "$W/receipt"
cp "$W/original-helper" "$ROOT/zapret/common/nft.sh"
ip netns exec "$N" nft -f - <<'EOF'
flush chain inet zapret postrouting
add rule inet zapret postrouting tcp dport 443 queue num 200 bypass
EOF
signal_test_pid "$job" TERM "$owner_identity"
wait "$job" || true
if guard recover; then echo 'Unprotected live queue permitted recovery' >&2; exit 1; fi
hold_present
mv "$W/receipt" "$receipt"
guard recover
if hold_present; then echo 'Abandoned hold was retained' >&2; exit 1; fi
test ! -e "$W/forkop-proxy-transport-upgrade"
grep -q FORKOP_NFQ_GUARD "$ROOT/zapret/common/nft.sh"
ip netns exec "$N" nft list table inet zapret | grep -q 'ct mark & 0x02000000'
echo CANCELLED_UPGRADE_RECOVERED_AFTER_LIVE_QUEUE_REPAIR

# A cancelled package replacement may leave its new helper installed while
# no runtime chain exists yet. The future producer still needs verification.
ip netns exec "$N" sleep 60 &
job=$!
guard hold "$job"
ip netns exec "$N" nft delete table inet zapret
mv "$receipt" "$W/receipt"
cp "$W/original-helper" "$ROOT/zapret/common/nft.sh"
if guard release "$job"; then echo 'Unverified producer permitted release' >&2; exit 1; fi
signal_test_pid "$job" TERM "$owner_identity"
wait "$job" || true
if guard recover; then echo 'Absent live table concealed an unverified producer' >&2; exit 1; fi
hold_present
# Retry takeover must retain the original producer baseline.
guard hold "$$"
if guard release "$$"; then echo 'Retry replaced the original producer baseline' >&2; exit 1; fi
# A 3.2.2 hold only recorded its owner. Missing metadata stays conservative.
rm "$W/forkop-proxy-transport-upgrade/baseline.json"
if guard release "$$"; then echo 'Legacy state allowed an unverified producer' >&2; exit 1; fi
hold_present
mv "$W/receipt" "$receipt"
guard release "$$"
if hold_present; then echo 'Verified producer did not release legacy hold' >&2; exit 1; fi
grep -q FORKOP_NFQ_GUARD "$ROOT/zapret/common/nft.sh"
echo CANCELLED_UPGRADE_WAITS_FOR_PRODUCER_EVEN_WITHOUT_LIVE_TABLE

guard hold "$$"
mv "$ROOT/zapret" "$W/removed-zapret"
guard release "$$"
if hold_present; then echo 'Removed producer retained its hold' >&2; exit 1; fi
mv "$W/removed-zapret" "$ROOT/zapret"
echo ABSENT_PRODUCER_WITHOUT_LIVE_QUEUE_RELEASED

mkdir -p "$ROOT/zapret2/common" "$ROOT/zapret2/nfq2"
cp "$W/original-helper" "$ROOT/zapret2/common/nft.sh"
printf 'foreign binary' > "$ROOT/zapret2/nfq2/nfqws2"
ip netns exec "$N" nft -f - <<'EOF'
table inet zapret {
 chain postrouting { tcp dport 443 queue num 200 bypass; }
}
table inet zapret2 {
 chain postrouting { tcp dport 8443 queue num 201 bypass; }
}
EOF
ip netns exec "$N" nft -s list table inet zapret2 > "$W/unrelated.before"
guard hold "$$"
guard release "$$"
ip netns exec "$N" nft -s list table inet zapret2 > "$W/unrelated.after"
cmp "$W/unrelated.before" "$W/unrelated.after"
cmp "$W/original-helper" "$ROOT/zapret2/common/nft.sh"
echo UNRELATED_PREEXISTING_PRODUCER_AND_QUEUES_PRESERVED

guard remove
guard remove
cmp "$W/original-helper" "$ROOT/zapret/common/nft.sh"
ip netns exec "$N" nft -s list table inet zapret > "$W/restored.rules"
cmp "$W/foreign.rules.before" "$W/restored.rules"
if ip netns exec "$N" nft list table inet forkop_proxy_transport; then
    echo 'Forkop table survived removal' >&2
    exit 1
fi
guard prepare
printf '\n# Local helper change\n' >> "$ROOT/zapret/common/nft.sh"
guard remove
grep -Fxq '# Local helper change' "$ROOT/zapret/common/nft.sh"
if grep -q FORKOP_NFQ_GUARD "$ROOT/zapret/common/nft.sh"; then exit 1; fi
echo OWNED_GUARDS_REMOVED_AND_LOCAL_HELPER_CHANGES_PRESERVED

echo foreign-update >> "$ROOT/zapret/nfq/nfqws"
sha256sum "$ROOT/zapret/common/nft.sh" > "$W/changed.before"
guard prepare
sha256sum -c "$W/changed.before"
echo OWNERSHIP_HASH_MISMATCH_NOT_ADOPTED
ip netns exec "$N" env FORKOP_ZAPRET_ROOT="$W/absent" FORKOP_PROXY_TRANSPORT_RUN_DIR="$W" ucode "$G" prepare
test ! -e "$W/absent"
echo ABSENT_ZAPRET_NOT_INSTALLED
