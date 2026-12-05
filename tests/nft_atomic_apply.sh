#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
FORKOP_LIB="$ROOT_DIR/forkop/files/usr/lib"
NFT_UC="$FORKOP_LIB/nft/apply.uc"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
mkdir -p "$WORK_DIR/bin"
cat >"$WORK_DIR/bin/nft" <<'EOF_NFT'
#!/bin/sh
printf '%s\n' "$*" >>"$NFT_ATOMIC_LOG"
[ -n "${NFT_ATOMIC_CAPTURE:-}" ] && [ "$1" = "-f" ] && cat "$2" >>"$NFT_ATOMIC_CAPTURE"
if [ "$1" = "-f" ] && [ -n "${NFT_ATOMIC_INCLUDED:-}" ] &&
   grep -Fxq 'include "/proc/self/fd/3"' "$2"; then
    cat <&3 >"$NFT_ATOMIC_INCLUDED" || exit 1
    case "${NFT_ATOMIC_REJECT_AUGMENTED:-never}" in
      always) exit 1 ;;
      stale)
        if grep -Fq 'services/restarting/instance1' "$2"; then exit 1; fi
        ;;
    esac
fi
[ "${NFT_ATOMIC_FAIL:-}" = "$1 $2" ] && exit 1
[ "$1" = "list" ] && exit 1
exit 0
EOF_NFT
chmod +x "$WORK_DIR/bin/nft"
printf '149.154.160.0/20\n2001:db8::/32\n' >"$WORK_DIR/telegram.txt"
: >"$WORK_DIR/nft.log"
printf '# first part of the batch\n' >"$WORK_DIR/candidate.nft"

PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" \
FORKOP_NFT_BATCH_FILE="$WORK_DIR/candidate.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-add-file-chunks-to-set \
    "$WORK_DIR/telegram.txt" ForkopTable forkop_subnets ips '' 5000
[ ! -s "$WORK_DIR/nft.log" ] || fail "candidate preparation touched active nft"
[ "$(head -n 1 "$WORK_DIR/candidate.nft")" = '# first part of the batch' ] ||
  fail "candidate append replaced earlier commands"
grep -Fq 'add element inet ForkopTable forkop_subnets { 149.154.160.0/20,2001:db8::/32 }' "$WORK_DIR/candidate.nft" ||
  fail "candidate lost Telegram IPv4 CIDR"

PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-apply-candidate-batch "$WORK_DIR/candidate.nft"
[ "$(wc -l <"$WORK_DIR/nft.log")" -eq 2 ] || fail "candidate was not applied as one check/apply pair"
grep -Fxq -- "-c -f $WORK_DIR/candidate.nft" "$WORK_DIR/nft.log" || fail "candidate syntax check missing"
grep -Fxq -- "-f $WORK_DIR/candidate.nft" "$WORK_DIR/nft.log" || fail "candidate apply missing"

mkdir -p "$WORK_DIR/modules/service"
cat >"$WORK_DIR/modules/service/bypass.uc" <<'EOF_BYPASS'
let discoveries = 0;
return {
    CHAIN: "service_bypass",
    candidate_rules: (table) => {
        let fixture = getenv("NFT_ATOMIC_REJECT_AUGMENTED");
        if (fixture == "unavailable")
            return null;
        if (fixture == "empty")
            return "";
        let rules = 'add rule inet ' + table + ' service_bypass socket cgroupv2 level 3 "services/telemt/instance1" counter accept comment "telemt:123"\n';
        discoveries++;
        if (discoveries == 1 && fixture == "stale")
            rules += 'add rule inet ' + table + ' service_bypass socket cgroupv2 level 3 "services/restarting/instance1" counter accept comment "restarting:456"\n';
        return rules;
    }
};
EOF_BYPASS

cat >"$WORK_DIR/bin/logger" <<'EOF_LOGGER'
#!/bin/sh
[ -z "${NFT_ATOMIC_DIAGNOSTICS:-}" ] || printf '%s\n' "$*" >>"$NFT_ATOMIC_DIAGNOSTICS"
EOF_LOGGER
chmod +x "$WORK_DIR/bin/logger"

for reject in never stale always unavailable empty; do
  : >"$WORK_DIR/nft.log"
  : >"$WORK_DIR/augmented.nft"
  : >"$WORK_DIR/included.nft"
  : >"$WORK_DIR/diagnostics.log"
  PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" \
    NFT_ATOMIC_CAPTURE="$WORK_DIR/augmented.nft" NFT_ATOMIC_INCLUDED="$WORK_DIR/included.nft" \
    NFT_ATOMIC_REJECT_AUGMENTED="$reject" NFT_ATOMIC_DIAGNOSTICS="$WORK_DIR/diagnostics.log" \
    ucode -L "$WORK_DIR/modules" -L "$FORKOP_LIB" "$NFT_UC" \
      nft-apply-candidate-batch "$WORK_DIR/candidate.nft" ForkopTable ||
    fail "applying candidate with optional service rules failed"
  if [ "$reject" = unavailable ] || [ "$reject" = empty ]; then
    [ ! -s "$WORK_DIR/included.nft" ] &&
    [ "$(wc -l <"$WORK_DIR/nft.log")" -eq 2 ] &&
    grep -Fxq -- "-f $WORK_DIR/candidate.nft" "$WORK_DIR/nft.log" ||
      fail "unavailable or empty service rules did not apply the base directly"
  else
    cmp -s "$WORK_DIR/candidate.nft" "$WORK_DIR/included.nft" ||
      fail "augmented transaction did not include the unchanged base candidate"
    grep -Fq 'add rule inet ForkopTable service_bypass socket cgroupv2 level 3 "services/telemt/instance1"' \
      "$WORK_DIR/augmented.nft" || fail "augmented transaction omitted the service rule"
  fi
  case "$reject" in
    never)
      [ "$(wc -l <"$WORK_DIR/nft.log")" -eq 2 ] ||
        fail "successful service rule application performed extra transactions"
      ;;
    stale)
      [ "$(wc -l <"$WORK_DIR/nft.log")" -eq 3 ] &&
      [ "$(grep -Fc 'services/telemt/instance1' "$WORK_DIR/augmented.nft")" -eq 2 ] &&
      [ "$(grep -Fc 'services/restarting/instance1' "$WORK_DIR/augmented.nft")" -eq 1 ] &&
      ! grep -Fxq -- "-f $WORK_DIR/candidate.nft" "$WORK_DIR/nft.log" ||
        fail "retry did not preserve the stable service rule after rediscovery"
      ;;
    always)
      [ "$(wc -l <"$WORK_DIR/nft.log")" -eq 4 ] &&
      [ "$(tail -n 1 "$WORK_DIR/nft.log")" = "-f $WORK_DIR/candidate.nft" ] ||
        fail "failed service rules did not fall back after one retry"
      grep -Fq '[warn] Applied nftables without service exclusions because the nftables transaction with service exclusions failed.' \
        "$WORK_DIR/diagnostics.log" || fail "nftables fallback was not reported"
      ;;
    unavailable)
      grep -Fq '[warn] Applied nftables without service exclusions because the OpenWrt service list is unavailable.' \
        "$WORK_DIR/diagnostics.log" || fail "service discovery fallback was not reported"
      ;;
  esac
  case "$reject" in
    never|stale|empty)
      [ ! -s "$WORK_DIR/diagnostics.log" ] || fail "normal apply or successful rediscovery logged degradation"
      ;;
  esac
done

: >"$WORK_DIR/nft.log"
if PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" FORKOP_NFT_CANDIDATE_FAIL_PHASE=prepare \
  FORKOP_NFT_BATCH_FILE="$WORK_DIR/prepare-failed.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-add-file-chunks-to-set \
    "$WORK_DIR/telegram.txt" ForkopTable forkop_subnets ips '' 5000; then
  fail "injected candidate preparation failure was accepted"
fi
[ ! -s "$WORK_DIR/nft.log" ] || fail "preparation failure touched live nft"

# The next command crosses a real file size limit. Ignore SIGXFSZ so the
# write/flush status, rather than process termination, rejects the candidate.
printf '#%1019s\n' '' >"$WORK_DIR/short.nft"
if (
  trap '' XFSZ
  ulimit -f 1
  PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" \
    FORKOP_NFT_BATCH_FILE="$WORK_DIR/short.nft" \
    ucode -L "$FORKOP_LIB" "$NFT_UC" nft-add-file-chunks-to-set \
      "$WORK_DIR/telegram.txt" ForkopTable forkop_subnets ips '' 5000
); then
  fail "short candidate write was accepted"
fi
[ ! -s "$WORK_DIR/nft.log" ] || fail "short write attempted live nft"

: >"$WORK_DIR/nft.log"
if PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" NFT_ATOMIC_FAIL='-c -f' \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-apply-candidate-batch "$WORK_DIR/candidate.nft"; then
  fail "invalid candidate check was accepted"
fi
[ "$(wc -l <"$WORK_DIR/nft.log")" -eq 1 ] || fail "apply ran after failed candidate validation"

for phase in check apply; do
  : >"$WORK_DIR/nft.log"
  if PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" FORKOP_NFT_CANDIDATE_FAIL_PHASE="$phase" \
    ucode -L "$FORKOP_LIB" "$NFT_UC" nft-apply-candidate-batch "$WORK_DIR/candidate.nft"; then
    fail "injected candidate $phase failure was accepted"
  fi
  if [ "$phase" = check ]; then
    [ ! -s "$WORK_DIR/nft.log" ] || fail "injected candidate check failure touched nft"
  else
    [ "$(wc -l <"$WORK_DIR/nft.log")" -eq 1 ] &&
      grep -Fxq -- "-c -f $WORK_DIR/candidate.nft" "$WORK_DIR/nft.log" ||
      fail "injected candidate apply failure did not stop before live apply"
  fi
done

# The cross-component guard is a separate, real nft transaction. It must not
# be appended to the final candidate: while sing-box changes generation, this
# hook drops marked protected packets before the TPROXY hook can deliver them
# to a process with a different route config.
: >"$WORK_DIR/nft.log"
: >"$WORK_DIR/guard.nft"
PATH="$WORK_DIR/bin:$PATH" NFT_ATOMIC_LOG="$WORK_DIR/nft.log" NFT_ATOMIC_CAPTURE="$WORK_DIR/guard.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" install-transition-guard ForkopTable 0x04000000
[ "$(wc -l <"$WORK_DIR/nft.log")" -eq 3 ] || fail "transition guard was not checked, presence-checked, and atomically applied"
grep -Fq 'add chain inet ForkopTable forkop_transition_guard { type filter hook prerouting priority -101; policy accept; }' "$WORK_DIR/guard.nft" ||
  fail "transition guard hook was not built"
grep -Fq 'meta mark & 0x04000000 == 0x04000000 counter drop' "$WORK_DIR/guard.nft" ||
  fail "transition guard does not fail closed for protected traffic"

cat >"$WORK_DIR/discord-fixture.json" <<'JSON'
{
  "section": [{
    ".name": "discord",
    ".type": "section",
    "enabled": "1",
    "action": "outbound",
    "community_lists": ["discord"]
  }]
}
JSON
cat >"$WORK_DIR/discord.lst" <<'EOF_DISCORD'
104.16.0.0/12
2606:4700::/32
66.22.196.0/22
162.159.128.0/21
EOF_DISCORD

ucode -L "$FORKOP_LIB" -e '
let ip = require("core.ip");
if (!ip.is_cloudflare_shared_cidr("104.16.0.0/12")) exit(1);
if (!ip.is_cloudflare_shared_cidr("2606:4700::/32")) exit(2);
if (ip.is_cloudflare_shared_cidr("162.159.128.0/21")) exit(3);
' || fail "Cloudflare shared-range classification is incorrect"

FORKOP_NFT_BATCH_FILE="$WORK_DIR/discord.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-add-community-subnet-file-for-section-fixture \
    "$WORK_DIR/discord-fixture.json" discord discord "$WORK_DIR/discord.lst" \
    ForkopTable forkop_subnets forkop_ip_ports source_interfaces \
    forkop_discord_subnets 0x04000000 5000 forkop_subnets6 forkop_ip6_ports forkop_discord_subnets6
grep -Fq 'discord_subnets { 66.22.196.0/22,162.159.128.0/21 }' "$WORK_DIR/discord.nft" ||
  fail "Discord-owned IPv4 ranges were not kept as ordinary subnets"
grep -Fq 'discord_udp_ip_ports { 104.16.0.0/12 . 443' "$WORK_DIR/discord.nft" ||
  fail "shared Cloudflare IPv4 range was not scoped to Discord voice ports"
grep -Fq 'discord_udp_ip6_ports { 2606:4700::/32 . 443' "$WORK_DIR/discord.nft" ||
  fail "shared Cloudflare IPv6 range was not scoped to Discord voice ports"
if grep -Fq 'discord_subnets { 104.16.0.0/12' "$WORK_DIR/discord.nft"; then
  fail "104.16.0.0/12 leaked into the ordinary Discord subnet set"
fi
grep -Fq '19294-19344' "$WORK_DIR/discord.nft" || fail "Discord Cloudflare voice port range is missing"

FORKOP_NFT_BATCH_FILE="$WORK_DIR/discord-rules.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-add-section-priority-rules-fixture \
    "$WORK_DIR/discord-fixture.json" ForkopTable source_interfaces localv4 localv6 0x04000000 198.18.0.0/15 2001:2::/112
grep -Fq 'ip daddr . udp dport @forkop_rule_discord_udp_ip_ports' "$WORK_DIR/discord-rules.nft" ||
  fail "Discord shared ranges have no UDP voice interception rule"
if grep -Fq 'tcp dport @forkop_rule_discord_udp_ip_ports' "$WORK_DIR/discord-rules.nft"; then
  fail "Discord shared ranges unexpectedly intercept TCP"
fi

FORKOP_NFT_BATCH_FILE="$WORK_DIR/outbound-mark.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-create-runtime-base \
    ForkopMarkTest localv4 common ports ip_ports interfaces br-lan \
    0x04000000 0x08000000 198.18.0.0/15 18602 0 \
    localv6 common6 ip_ports6 2001:2::/112 ::1
grep -Fq 'meta mark & 0x08000000 == 0x08000000 counter return' "$WORK_DIR/outbound-mark.nft" ||
  fail "own-traffic bypass lost its mask"
if grep -Fq 'meta mark 0x08000000 counter return' "$WORK_DIR/outbound-mark.nft"; then
  fail "own-traffic bypass still requires exact equality"
fi

printf 'outbound mark generation checks passed\n'
FORKOP_NFT_BATCH_FILE="$WORK_DIR/outbound-mark.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-create-runtime-output-rules \
    ForkopMarkTest localv4 common ports ip_ports 0x04000000 198.18.0.0/15 \
    localv6 common6 ip_ports6 2001:2::/112
grep -Fq 'mangle_output ip daddr != 198.18.0.0/15 jump service_bypass' "$WORK_DIR/outbound-mark.nft" &&
grep -Fq 'mangle_output ip6 daddr != 2001:2::/112 jump service_bypass' "$WORK_DIR/outbound-mark.nft" ||
  fail "service bypass did not distinguish real IPv4 and IPv6 destinations from FakeIP"
if grep -Eq '@(common6?|ports|ip_ports6?)( |$)' "$WORK_DIR/outbound-mark.nft"; then
  fail "obsolete common-set classifiers are still emitted"
fi
# A LAN client's packet carries the FakeIP mark, the router's own the router mark.
for entry in "mangle 0x04000000" "mangle_output 0x10000000"; do
  set -- $entry
  chain=$1
  mark=$2
  grep -Fq "$chain ip daddr 198.18.0.0/15 meta l4proto tcp meta mark set $mark" "$WORK_DIR/outbound-mark.nft" ||
    fail "$chain lost FakeIP TCP capture"
  grep -Fq "$chain ip daddr 198.18.0.0/15 meta l4proto udp meta mark set $mark" "$WORK_DIR/outbound-mark.nft" ||
    fail "$chain lost FakeIP UDP capture"
done
cat >"$WORK_DIR/protocols.json" <<'JSON'
{"section":[
  {".name":"capture","enabled":"1","action":"connection","ip_cidr":["11.0.0.1/32"]},
  {".name":"bypass","enabled":"1","action":"bypass","ip_cidr":["11.0.0.2/32"]}
]}
JSON
FORKOP_NFT_BATCH_FILE="$WORK_DIR/protocols.nft" \
  ucode -L "$FORKOP_LIB" "$NFT_UC" nft-add-section-priority-rules-fixture \
    "$WORK_DIR/protocols.json" ForkopMarkTest interfaces localv4 localv6 0x04000000
grep -Fq '@forkop_rule_capture_subnets meta l4proto { tcp, udp } meta mark set 0x04000000 counter accept' "$WORK_DIR/protocols.nft" ||
  fail "subnet capture still marks protocols unsupported by TPROXY"
grep -Fq '@forkop_rule_bypass_subnets counter accept' "$WORK_DIR/protocols.nft" ||
  fail "subnet bypass was restricted to TCP/UDP"
printf 'minimal classifier and capture protocol checks passed\n'
printf 'transition guard checks passed\n'
printf 'atomic nft candidate checks passed\n'
