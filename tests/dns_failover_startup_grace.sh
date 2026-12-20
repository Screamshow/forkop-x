#!/bin/sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
FORKOP_LIB="$ROOT/forkop/files/usr/lib"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
{
cat <<'UC'
let runtime_health=require("core.runtime_health");
let now=0, probes=[], applies=[], finished=false;
const STATE_FILE="state",LIB_DIR="lib",STATE_UC="state.uc",CORE_GRACE_SECONDS=90;
let common={read_json_file: () => ({version:1, health:{}, main_servers:["a","b"],
    bootstrap_servers:["a","b"],main_index:0,bootstrap_index:0})};
function duration_seconds(v,f){return f;}
function probe_timeout(v){return 2;}
function failure_threshold(v){return 3;}
function now_seconds(){return now;}
function clock(monotonic){return [now,0];}
function command_output_from_args(args){
 if(now>=110 && now<120)return "";
 return sprintf("%J",{pid:now<100?42:43,start_ticks:now<100?100:200});
}
function command_success_from_args(args){if(now>=230){finished=true;die("fixture done");}now+=10;return true;}
function choose_index(kind,state,current,timeout,recovery){
 push(probes,{now,recovery});return {index:1,alive:false};
}
function apply_selections(state,selections){
 if(length(keys(selections))>0)push(applies,now);
 return true;
}
function log_message(m,l){}
function update_dns_outage(){}
UC
sed -n '/^function failover_confirmed(/,/^}/p' "$FORKOP_LIB/xrust/dns_failover.uc"
sed -n '/^function select_sections(/,/^}/p; /^function worker(/,/^}/p' "$FORKOP_LIB/xrust/dns_failover.uc"
cat <<'UC'
try { worker(); } catch(e) { if(!finished) die(e); }
assert(finished, "worker exited before fixture finished");
if(length(probes)!=8)die("unexpected startup/restart probe count\n");
for(let probe in probes)
 if(probe.recovery || (probe.now!=90 && probe.now!=210 && probe.now!=220 && probe.now!=230))die("probe inside startup grace\n");
if(sprintf("%J",applies)!="[ 230 ]")die("stale failure strikes survived restart/absence\n");
print("DNS worker startup/restart grace and strike-reset checks passed\n");
UC
} > "$WORK/worker.uc"
ucode -L "$FORKOP_LIB" "$WORK/worker.uc"

{
cat <<'UC'
const STATE_FILE = "state", LIB_DIR = "lib", STATE_UC = "state.uc", CORE_GRACE_SECONDS = 90;
let now, sustained_outage, switches, finished, logs, query_mode;
let common = { read_json_file: () => ({ version: 1, health: { failure_threshold: "3" },
    main_servers: ["primary", "backup"], bootstrap_servers: ["primary", "backup"],
    main_index: 0, bootstrap_index: 0, dns_query_mode: query_mode }) };
let runtime_health = { observe_runtime: () => ({ ready: true }) };
function settings() { die("worker read unapplied settings"); }
function duration_seconds(value, fallback) { return fallback; }
function probe_timeout() { return 2; }
function failure_threshold(value) { return int(value); }
function now_seconds() { return now; }
function clock() { return [now, 0]; }
function command_output_from_args() { return "{}"; }
function command_success_from_args() {
    if (now >= 120) {
        finished = true;
        die("fixture done");
    }
    now++;
    return true;
}
function probe_port(kind, index, timeout) {
    if (query_mode == "parallel") {
        assert((kind == "active" || kind == "bootstrap") && index == 0,
            "parallel mode must probe the canonical groups");
        return now < 60 || now >= 100;
    }
    return index == 1 || (sustained_outage ? now < 60 || now >= 100 : now != 60);
}
function apply_selections(state, selections) {
    assert(query_mode != "parallel", "parallel monitoring must not switch priorities");
    let main = selections.main != null ? selections.main.index : state.main_index;
    let bootstrap = selections.bootstrap != null ? selections.bootstrap.index : state.bootstrap_index;
    if (state.main_index != main || state.bootstrap_index != bootstrap)
        push(switches, [now, main, bootstrap]);
    state.main_index = main;
    state.bootstrap_index = bootstrap;
    return true;
}
function log_message(message) { push(logs, [now, message]); }
UC
sed -n '/^function probe_canonical_main(/,/^}/p; /^function choose_index(/,/^}/p; /^function failover_confirmed(/,/^}/p; /^function update_dns_outage(/,/^}/p; /^function select_sections(/,/^}/p; /^function worker(/,/^}/p' \
    "$FORKOP_LIB/xrust/dns_failover.uc"
cat <<'UC'
function run_worker() {
    finished = false;
    logs = [];
    try { worker(); } catch(e) { if (!finished) die(e); }
    assert(finished, "worker exited on unapplied edit");
}
now = 0;
sustained_outage = false;
switches = [];
run_worker();
assert(length(switches) == 0, "recovery timer bypassed failover threshold");
now = 0;
sustained_outage = true;
switches = [];
run_worker();
assert(sprintf("%J", switches) == "[ [ 80, 1, 1 ], [ 120, 0, 0 ] ]",
    "three failures should switch both resolvers; recovery should restore their higher priorities");
print("DNS worker honors failure threshold and higher-priority recovery despite unapplied UCI changes\n");
now = 0;
query_mode = "parallel";
run_worker();
assert(length(logs) == 3, "parallel probes should produce one warning per outage and one recovery");
assert(logs[0][0] == 60 && logs[0][1] == "all configured bootstrap DNS servers are unavailable");
assert(logs[1][0] == 80 && logs[1][1] == "all configured main DNS servers are unavailable");
assert(logs[2][0] == 100 && logs[2][1] == "DNS availability restored");
print("Parallel DNS retains threshold and recovery logging without switching priorities\n");
UC
} > "$WORK/recovery-timer.uc"
ucode "$WORK/recovery-timer.uc"

{
cat <<'UC'
let bootstrap_endpoint = require("dns.bootstrap_endpoint");
let common = require("core.common");
const STATE_FILE = "state", SERVICE_BIN = "forkop";
let logs = [];
let written;
function as_string(value) { return "" + value; }
function write_state(path, value) { written = value; return true; }
function command_status() { return 0; }
function command_from_args(args) { return join(" ", args); }
function remove_file() {}
function log_message(message) { push(logs, message); }
UC
sed -n '/^function clone_state(/,/^}/p; /^function apply_selections(/,/^}/p' "$FORKOP_LIB/xrust/dns_failover.uc"
cat <<'UC'
let state = { bootstrap_dns_type: "doh", bootstrap_index: 0,
    bootstrap_servers: ["https://1.1.1.1/primary-secret", "[2001:db8::53]:8443/backup-secret?token=private"] };
assert(apply_selections(state, { bootstrap: { index: 1, reason: "active_dead" } }));
assert(written.bootstrap_servers[1] == state.bootstrap_servers[1] && state.bootstrap_index == 1);
assert(apply_selections(state, { bootstrap: { index: 0, reason: "recovery" } }));
assert(logs[0] == "switched bootstrap DNS to priority 2 ([2001:db8::53]:8443, active_dead)");
assert(logs[1] == "switched bootstrap DNS to priority 1 (1.1.1.1, recovery)");
print("Bootstrap failover and recovery logs omit DoH paths\n");
UC
} > "$WORK/bootstrap-switch-log.uc"
ucode -L "$FORKOP_LIB" "$WORK/bootstrap-switch-log.uc"

ucode -L "$FORKOP_LIB" -e '
let dns = require("xrust.dns");
let applied = dns.state_template({dns_query_mode: "sequential", dns_server: ["192.0.2.1", "192.0.2.2"]});
applied.config_path = "/active/config.json";
let selection = dns.failover_selection(applied, {...applied, main_index: 1, config_path: "/edited/config.json"});
assert(selection.config_path == "/active/config.json");
assert(dns.server_config_from_state(selection).server == "192.0.2.2");
assert(dns.failover_selection(applied, {...applied, main_index: 2}) == null);
assert(dns.failover_selection(applied, {...applied, main_servers: ["192.0.2.3"]}) == null);

let encrypted = dns.state_template({dns_query_mode: "sequential", dns_type: "doh", bootstrap_dns_server: ["77.88.8.8", "[2001:db8::53]:8443/custom"]});
let failover = dns.failover_selection(encrypted, {...encrypted, bootstrap_index: 1});
let resolver = dns.bootstrap_config_from_state(failover);
assert(resolver.type == "https" && resolver.server == "2001:db8::53" && resolver.server_port == 8443);
assert(resolver.path == "/custom" && resolver.detour == null && resolver.domain_resolver == null);
assert(resolver.tls.server_name == "[2001:db8::53]" && resolver.tls.disable_sni &&
    resolver.tls.verify_server_name == "2001:db8::53" && resolver.tls.insecure == null);
assert(dns.failover_selection(encrypted, {...encrypted, dns_type: "udp"}) == null);
'

# Exercise the runtime transaction with an applied provider configuration.
cat >"$WORK/check-xrust" <<'SH'
#!/bin/sh
[ "$1" = check ] && [ "$2" = -c ] && [ -s "$3" ]
SH
chmod +x "$WORK/check-xrust"
ucode -L "$FORKOP_LIB" -e '
let dns = require("xrust.dns");
let common = require("core.common");
let state = dns.state_template({dns_query_mode:"sequential", dns_server:["192.0.2.1", "192.0.2.2"],
    bootstrap_dns_server:["192.0.2.1", "192.0.2.2"]});
state.provider = true;
state.provider_routes = [
    { server:"192.0.2.1", device:"wan1", mark:256 },
    { server:"192.0.2.2", device:"wan2", mark:512 }
];
state.config_path = ARGV[0] + "/xrust.json";
let inherited = dns.tunnel_dns_tag("inherited");
state.inherited_tunnel_dns = [ inherited ];
let cfg = dns.config_from_state(state);
dns.add_tunnel_dns_server(cfg.servers, cfg.servers[1], inherited, "section-tunnel", "", "");
dns.add_tunnel_dns_server(cfg.servers, cfg.servers[1], dns.tunnel_dns_tag("explicit"),
    "explicit-tunnel", "9.9.9.9", "udp");
assert(common.write_private_json_file(state.config_path, {dns:{servers:cfg.servers}}));
assert(common.write_private_json_file(ARGV[0] + "/applied-provider.json", state));
assert(common.write_private_json_file(ARGV[0] + "/failover-provider.json", {...state, main_index:1}));
' "$WORK"
stage=$(TMPDIR="$WORK" FORKOP_LIB="$FORKOP_LIB" FORKOP_XRUST_BIN="$WORK/check-xrust" \
  FORKOP_DNS_FAILOVER_STATE_FILE="$WORK/applied-provider.json" \
  ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/runtime.uc" prepare-dns-config "$WORK/failover-provider.json")
staged_config=$(printf '%s\n' "$stage" | cut -f3)
ucode -L "$FORKOP_LIB" -e '
let common = require("core.common");
let dns = require("xrust.dns");
let servers = common.read_json_file(ARGV[0]).dns.servers;
let main = servers[1];
let inherited = filter(servers, server => server.tag == dns.tunnel_dns_tag("inherited"))[0];
let explicit = filter(servers, server => server.tag == dns.tunnel_dns_tag("explicit"))[0];
assert(main.server == "192.0.2.2" && main.detour == "provider-dns-wan-wan2-200");
assert(inherited.server == main.server && inherited.detour == "section-tunnel");
assert(explicit.server == "9.9.9.9" && explicit.detour == "explicit-tunnel");
' "$staged_config"
echo 'Provider DNS failover preserves inherited and explicit tunnel detours'

cat > "$WORK/uci" <<'UCI'
forkop.inherited=section
forkop.explicit=section
forkop.explicit.native_tunnel_dns_address=9.9.9.9
UCI
{
cat <<'UC'
let fs = require("fs");
let common = require("core.common");
let uci_core = require("core.uci");
let runtime_dns = require("xrust.dns");
let connections = require("config.connections");
const CONFIG_NAME = "forkop", STATE_FILE = ARGV[0], SECTION_CACHE_DIR = ARGV[1];
let cfg = { config_path: "/old/config.json", dns_server: ["192.0.2.1", "192.0.2.2"] };
function settings() { return cfg; }
UC
sed -n '/^function applied_worker_state(/,/^}/p' "$FORKOP_LIB/xrust/dns_failover.uc"
cat <<'UC'
let state = applied_worker_state(false);
assert(state.config_path == "/old/config.json");
assert(join(",", state.inherited_tunnel_dns) == runtime_dns.tunnel_dns_tag("inherited"));
fs.writefile(STATE_FILE, sprintf("%J", state));
cfg = { config_path: "/draft/config.json", dns_server: ["192.0.2.3"], dns_failover_failure_threshold: "9" };
let committed = { ...state, config_path: "/committed/config.json", main_servers: ["198.51.100.1", "198.51.100.2"],
    health: runtime_dns.health_settings({ dns_failover_failure_threshold: "5" }) };
assert(common.write_private_json_file(SECTION_CACHE_DIR + "/" + runtime_dns.APPLIED_DNS_CACHE_NAME, committed));
let next = applied_worker_state(false);
assert(next.config_path == "/committed/config.json" && next.main_servers[1] == "198.51.100.2");
assert(next.health.failure_threshold == "5");
let restored = applied_worker_state(true);
assert(restored.config_path == state.config_path && restored.main_servers[0] == state.main_servers[0]);
UC
} >"$WORK/applied.uc"
FORKOP_UCI_STATE_FILE="$WORK/uci" ucode -L "$FORKOP_LIB" "$WORK/applied.uc" "$WORK/applied.json" "$WORK"
echo 'DNS worker startup captures the applied path and inherited tunnel resolvers'


cat >"$WORK/service-state.uc" <<'UC'
if (ARGV[0] == "sing-box-service-runtime-pid")
    print("777\n");
UC
cat >"$WORK/dig" <<'SH'
#!/bin/sh
printf '%s\n' 192.0.2.99
SH
chmod +x "$WORK/dig"
cat >"$WORK/uci" <<'UCI'
forkop.settings=settings
forkop.settings.dns_query_mode=parallel
forkop.settings.dns_server=9.9.9.9
forkop.settings.bootstrap_dns_server=1.1.1.1
UCI
ucode -L "$FORKOP_LIB" -e '
let fs = require("fs");
let dns = require("xrust.dns");
let state = dns.state_template({ dns_query_mode: "sequential",
    dns_server: ["192.0.2.1", "192.0.2.2"], bootstrap_dns_server: ["198.51.100.1", "198.51.100.2"] });
state.health_probe_mode = "loopback-source-v1";
assert(fs.writefile(ARGV[0] + "/" + dns.APPLIED_DNS_CACHE_NAME, sprintf("%J", state)));
assert(fs.writefile(ARGV[0] + "/worker.json", sprintf("%J", { ...state, main_index: 1, bootstrap_index: 1 })));
' "$WORK"
PATH="$WORK:$PATH" FORKOP_LIB="$FORKOP_LIB" FORKOP_SECTION_CACHE_DIR="$WORK" \
  FORKOP_DNS_FAILOVER_STATE_FILE="$WORK/worker.json" FORKOP_UCI_STATE_FILE="$WORK/uci" \
  FORKOP_SERVICE_STATE_UC="$WORK/service-state.uc" \
  ucode -L "$FORKOP_LIB" "$FORKOP_LIB/diagnostics/runtime.uc" check-dns-available > "$WORK/check.json"
ucode -e '
let result = json(require("fs").readfile(ARGV[0]));
assert(result.dns_query_mode == "sequential" && result.dns_server == "192.0.2.2" &&
    result.bootstrap_dns_server == "198.51.100.2" && result.dns_status && result.bootstrap_dns_status);
print("DNS diagnostics use applied settings and current failover indexes despite changed UCI\n");
' "$WORK/check.json"
