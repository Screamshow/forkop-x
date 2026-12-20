#!/bin/sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB=${FORKOP_TEST_LIB:-$ROOT/forkop/files/usr/lib}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
run() { ucode -L "$LIB" "$LIB/$1.uc" "$2" "$WORK/input.json" "${3:-}"; }
export FORKOP_RUNTIME_STATE_DIR="$WORK"
export FORKOP_DNS_FAILOVER_STATE_FILE="$WORK/state.json"
fixture() {
  ucode -e '
  let rule = { ".name":"special", ".type":"section", action:"dns", enabled:"1",
      dns_type:"doh", dns_server:json(ARGV[1]), domain_suffix:["example.org"],
      dns_detour_enabled:"1", dns_detour_section:"vpn" };
  if (ARGV[2]) rule.dns_query_mode = ARGV[2];
  let data = {
    settings:{ ".name":"settings", ".type":"settings", dns_server:["1.1.1.1","8.8.4.4"], dns_query_mode:"parallel", bootstrap_dns_server:"8.8.8.8" },
    section:[rule, { ".name":"vpn", ".type":"section", action:"connection", enabled:"1",
        outbound_jsons:"{\"type\":\"direct\",\"tag\":\"test-wan\"}", domain_suffix:["other.example"] }]
  };
  require("fs").writefile(ARGV[0], sprintf("%J", data));' "$WORK/input.json" "$1" "$2"
}
check() {
  run config/validator validate-runtime-fixture '{}'
  ucode -L "$LIB" "$LIB/xrust/generator.uc" generate-config-fixture "$WORK/input.json" "$WORK/config.json" 127.0.0.1 0 1 '' 0.0.71
  ucode -e '
    let dns = json(require("fs").readfile(ARGV[0])).dns;
    let tag = "special-dns-server";
    let servers = {};
    for (let server in dns.servers) servers[server.tag] = server;
    assert(length(filter(dns.rules, r => r.server == tag)) > 0, "missing DNS action");
    let group = servers[tag];
    if (ARGV[1] == "single") {
        assert(group.type == "https" && group.server == "9.9.9.9", "legacy address");
    } else if (ARGV[1] == "sequential") {
        assert(group.server == "9.9.9.9" && group.detour == "vpn-out", "first priority");
        assert(servers[tag + "-2"].path == "/custom", "standby");
    } else {
        assert(group.mode == ARGV[1] && length(group.servers) == 2, "wrong DNS group");
        assert((group.error_ttl == "1ns") == (ARGV[1] == "parallel"), "wrong error ttl");
        for (let member in group.servers)
            assert(servers[member].type == "https" && servers[member].detour == "vpn-out", "member detour");
        assert(servers[group.servers[1]].path == "/custom", "DoH path");
    }' "$WORK/config.json" "$1"
  if [ -n "${FORKOP_XRUST_BIN:-}" ]; then "$FORKOP_XRUST_BIN" check -c "$WORK/config.json"; fi
}
fixture '"9.9.9.9"' ''
check single
addresses='["9.9.9.9","dns.example/custom"]'
fixture "$addresses" ''
check parallel
before=$(run service/state sing-box-signature-fixture)
fixture "$addresses" sequential
check sequential
# Use the actual selection and patch code with isolated health responses.
export FORKOP_LIB="$LIB"
export TMPDIR="$WORK"
ucode -e '
let fs = require("fs"), cfg = ARGV[0];
let state = json(fs.readfile(cfg + ".section-cache/.dns-failover.json"));
state.config_path = cfg;
fs.writefile(ARGV[1], sprintf("%J",state));
' "$WORK/config.json" "$WORK/state.json"
sed '/^let mode = ARGV/,$d' "$LIB/xrust/dns_failover.uc" > "$WORK/select.uc"
cat >> "$WORK/select.uc" <<'UC'
let state = common.read_json_file(STATE_FILE);
let selections = {};
let failures = {};
let recovery = ARGV[0] == "recover";
select_sections(state, selections, failures, 1, 2, recovery);
if (!recovery) {
    assert(!length(selections), "premature switch");
    select_sections(state, selections, failures, 1, 2, false);
}
let tag = "special-dns-server";
assert(selections[tag]?.index == (recovery ? 0 : 1), "wrong priority");
state.section_dns[tag].active = selections[tag].index;
assert(write_state(ARGV[1], state), "write candidate");
UC
cat > "$WORK/dig" <<'SH'
#!/bin/sh
[ "$1" = -b ] && [ "$2" = "$UP" ] && echo 192.0.2.1
SH
chmod +x "$WORK/dig"
for phase in fail recover; do
  UP=127.48.0.2
  expected=dns.example
  if [ "$phase" = recover ]; then UP=127.48.0.1; expected=9.9.9.9; fi
  PATH="$WORK:$PATH" UP="$UP" ucode -L "$LIB" "$WORK/select.uc" "$phase" "$WORK/next.json"
  PATH="$WORK:$PATH" UP="$UP" ucode -L "$LIB" "$LIB/xrust/dns_failover.uc" probe-candidate "$WORK/next.json"
  if [ -n "${FORKOP_XRUST_BIN:-}" ]; then
    ucode -L "$LIB" "$LIB/xrust/runtime.uc" patch-dns-config "$WORK/next.json"
    ucode -e '
    let servers = json(require("fs").readfile(ARGV[0])).dns.servers;
    assert(filter(servers,s => s.tag=="special-dns-server")[0].server == ARGV[1], "section selection");
    assert(filter(servers,s => s.tag=="dns-server")[0].mode == "parallel", "main group lost");
    ' "$WORK/config.json" "$expected"
  fi
  PATH="$WORK:$PATH" UP=127.48.0.3 ucode -L "$LIB" "$LIB/xrust/dns_failover.uc" verify-state "$WORK/next.json"
  ucode -L "$LIB" "$LIB/xrust/dns_failover.uc" commit-state "$WORK/next.json"
  ucode -L "$LIB" "$LIB/xrust/generator.uc" generate-config-fixture "$WORK/input.json" "$WORK/rebuilt.json" 127.0.0.1 0 1 '' 0.0.71
  ucode -e '
    let servers = json(require("fs").readfile(ARGV[0])).dns.servers;
    assert(filter(servers,s => s.tag=="special-dns-server")[0].server == ARGV[1], "rebuild lost active DNS");
  ' "$WORK/rebuilt.json" "$expected"
done
[ "$before" != "$(run service/state sing-box-signature-fixture)" ]
fixture '["9.9.9.9","bad address!"]' parallel
if run config/validator validate-runtime-fixture '{}' 2>/dev/null; then exit 1; fi
echo "DNS section checks passed"
