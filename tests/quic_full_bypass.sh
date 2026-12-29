#!/usr/bin/env bash
set -euo pipefail
lib="$(cd "$(dirname "$0")/../forkop/files/usr/lib" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export FORKOP_IPV6_SYSCTL_DIR="$work/sysctl"
mkdir -p "$work/sysctl"/{all,lo}
printf '0\n' | tee "$work/sysctl/all/disable_ipv6" >"$work/sysctl/lo/disable_ipv6"
cat >"$work/rules.json" <<'JSON'
{"section":[
 {".name":"work","action":"bypass","fully_routed_ips":["192.0.2.0/28","2001:db8:1::/64"],"excluded_source_ip_cidr":["192.0.2.3","2001:db8:1::3"]},
 {".name":"single","action":"bypass","fully_routed_ips":["192.0.2.30"]},
 {".name":"partial","action":"bypass","source_ip_cidr":["192.0.2.20"],"ip_cidr":["203.0.113.0/24"]},
 {".name":"off","action":"bypass","enabled":"0","fully_routed_ips":["192.0.2.21"]},
 {".name":"proxy","action":"proxy","fully_routed_ips":["192.0.2.22"]}
]}
JSON
generate() {
    export FORKOP_NFT_BATCH_FILE="$work/$1.nft"
    : >"$FORKOP_NFT_BATCH_FILE"
    ucode -L "$lib" "$lib/nft/apply.uc" nft-add-direct-quic-rules-fixture test interfaces local4 local6 0x04000000 "$1"
    ucode -L "$lib" "$lib/nft/apply.uc" nft-add-section-priority-rules-fixture \
        "$work/rules.json" test interfaces local4 local6 0x04000000 198.18.0.0/15 2001:2::/112 "$1"
}
generate 0
if grep -q quic_forward "$work/0.nft"; then exit 1; fi
generate 1
grep -Fq 'udp dport 443 counter reject' "$work/1.nft"
test "$(grep -c '^insert rule inet test quic_forward ' "$work/1.nft")" = 4
grep -Fxq 'insert rule inet test quic_forward udp dport 443 ip saddr @forkop_rule_single_fully_sources ip daddr != @local4 ip daddr != 198.18.0.0/15 return' "$work/1.nft"
for family in ip ip6; do
    match="$(grep "^add rule inet test priority_rules $family saddr @forkop_rule_work_fully_sources" "$work/1.nft")"
    match="${match#*priority_rules }"
    grep -Fq "$family saddr != @forkop_rule_work_excluded_sources" <<<"$match"
    grep -Fxq "insert rule inet test quic_forward udp dport 443 ${match% counter accept} return" "$work/1.nft"
done
echo 'Full bypass preserves direct UDP/443 on both families'
