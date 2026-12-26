#!/bin/sh
# Phased test on an existing OpenWrt VM. No installed service/UCI changes.
# start prints WORK; keep a TCP connection to 127.0.0.1:19096 on the VM open
# through apply, then call cleanup. The test core forwards it to local sshd.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export FORKOP_LIB="$ROOT/forkop/files/usr/lib"
if [ "$1" = start ]; then
    : "${FORKOP_TEST_CORE:?test binary required}"
    WORK=$(mktemp -d /tmp/forkop-subscription-hot-live.XXXXXX)
else
    : "${WORK:?test work directory required}"
    case "$WORK" in /tmp/forkop-subscription-hot-live.*) ;; *) exit 1 ;; esac
fi
export WORK
export FORKOP_UCI_CONFIG_DIR="$WORK/uci"
export FORKOP_UCI_SAVE_DIR="$WORK/uci-save"
export FORKOP_RUNTIME_STATE_DIR="$WORK/state"
export FORKOP_SECTION_CACHE_DIR="$WORK/section-cache"
export FORKOP_RULESET_CACHE_DIR="$WORK/rulesets"
export FORKOP_RULESET_RUNTIME_CACHE_DIR="$WORK/runtime-rulesets"
export FORKOP_RULESET_RUNTIME_MANIFEST="$WORK/state/ruleset-cache-runtime.json"
export TMP_SUBSCRIPTION_FOLDER="$WORK/subscriptions"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK/subscription-cache"
export FORKOP_SUBSCRIPTION_APPLY_ERROR_FILE="$WORK/state/subscription-apply-error.json"
export FORKOP_STATE_UC="$WORK/provenance.uc"
export FORKOP_XRUST_BIN="$WORK/xrust"
export FORKOP_SING_BOX_BIN="$WORK/xrust"
export SB_CLASH_API_CONTROLLER_PORT=19097
export NO_PROXY='*' no_proxy='*'
export PATH="$WORK/bin:$PATH"
case "$1" in
cleanup)
    if test -f "$WORK/pid"; then
        pid=$(cat "$WORK/pid")
        if tr '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -Fq "$WORK/active.json"; then kill "$pid"; fi
    fi
    rm -rf "$WORK"
    exit 0
    ;;
start)
    mkdir -p "$WORK/uci" "$WORK/uci-save" "$WORK/state" "$WORK/section-cache" "$WORK/bin"
    # A non-default controller port otherwise triggers discovery of the real LAN.
    printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/ubus"
    chmod 700 "$WORK/bin/ubus"
    printf '%s\n' "$WORK/active.json" > "$WORK/state/xrust-config-path"
    cp "$FORKOP_TEST_CORE" "$WORK/xrust"
    chmod 755 "$WORK/xrust"
    cat > "$WORK/uci/forkop" <<EOF
config settings 'settings'
    option config_path '$WORK/active.json'
    option service_listen_address '127.0.0.1'
    option enable_yacd_wan_access '0'
EOF
    echo '{"old":true}' > "$WORK/section-cache/Proxy.json"
    cat > "$WORK/provenance.uc" <<'UC'
let fs=require("fs"),work=getenv("WORK"),pid=int(fs.readfile(work+"/pid"));
let ticks=require("core.process_identity").start_ticks(pid);
if(ticks==null||fs.readlink("/proc/"+pid+"/exe")!=work+"/xrust")exit(1);
print(sprintf("%J\n",{pid,start_ticks:int(ticks)}));
UC
    cat > "$WORK/make.uc" <<'UC'
let fs=require("fs"),work=getenv("WORK");
let config={inbounds:[{type:"direct",tag:"ssh",listen:"127.0.0.1",listen_port:19096,network:"tcp",override_address:"127.0.0.1",override_port:22}],
 outbounds:[{type:"direct",tag:"a"},{type:"direct",tag:"b"},
 {type:"selector",tag:"Proxy",outbounds:["a","b"],default:"a"}],route:{final:"Proxy"},
 experimental:{clash_api:{external_controller:"127.0.0.1:19097"},cache_file:{enabled:true,path:work+"/cache.db"}}};
fs.writefile(work+"/active.json",sprintf("%J",config));
push(config.outbounds,{type:"direct",tag:"c"});config.outbounds[2].outbounds=["a","b","c"];
fs.writefile(work+"/candidate.json",sprintf("%J",config));
UC
    ucode "$WORK/make.uc"
    "$WORK/xrust" run -c "$WORK/active.json" < /dev/null > "$WORK/core.log" 2>&1 &
    echo $! > "$WORK/pid"
    for i in $(seq 1 15); do
        if curl -fsS --max-time 1 http://127.0.0.1:19097/proxies >/dev/null 2>&1 &&
            ucode -L "$FORKOP_LIB" "$WORK/provenance.uc" >/dev/null; then echo "$WORK"; exit 0; fi
        sleep 1
    done
    cat "$WORK/core.log" >&2
    exit 1
    ;;
apply) ;;
*) exit 1 ;;
esac
{
cat <<'UC'
let fs=require("fs"),common=require("core.common");
let work=getenv("WORK"),LIB_DIR=getenv("FORKOP_LIB"),SECTION_CACHE_DIR=getenv("FORKOP_SECTION_CACHE_DIR");
let RUNTIME_STATE_DIR=getenv("FORKOP_RUNTIME_STATE_DIR"),SUBSCRIPTION_APPLY_ERROR_FILE=getenv("FORKOP_SUBSCRIPTION_APPLY_ERROR_FILE");
let uci_core=require("core.uci"), CONFIG_NAME="forkop", xrust=require("xrust.binary");
let RULESET_GUARD=getenv("FORKOP_RULESET_RUNTIME_CACHE_DIR")+"/guard.json",subscription_incomplete=false,ack_lost=false;
let PRIORITY_UC="priority",DNS_FAILOVER_UC="dns",subscription_failure_detail=null,subscription_outbounds_changed=false,fail_ack=false;
let as_string=common.as_string;
function trim(v){return replace(as_string(v),/^[ \t\r\n]+|[ \t\r\n]+$/g,"");}
function quote(v){return "'"+replace(as_string(v),/'/g,"'\\''")+"'";}
function capture(args){let p=fs.popen(join(" ",map(args,quote)),"r"),output=p.read("all"),status=int(p.close());return {output,status:status>255?int(status/256):status};}
function command_output_from_args(args){let r=capture(args);return r.status==0?r.output:"";}
function command_success_from_args(args){return capture(args).status==0;}
function ensure_dir(p){return fs.stat(p)!=null||fs.mkdir(p,0700);}
function read_json_file(p){try{return json(fs.readfile(p));}catch(e){return null;}}
function option(s,k,f){return s[k]||f;}
function uci_settings(){return uci_core.get_all(CONFIG_NAME,"settings");}
function module_capture(args){let command=["ucode","-L",LIB_DIR];for(let arg in args)push(command,arg);return capture(command);}
function module_success(args){
 if(args[0]==PRIORITY_UC||args[0]==DNS_FAILOVER_UC)return true;
 let ok=module_capture(args).status==0;
 if(args[1]=="apply" && fail_ack){
  if(!ok)die("hot apply failed before acknowledgment injection\n");
  ack_lost=true;
  return false;
 }
 return ok;
}
function xrust_runtime_success(args){
 if(args[0]=="prepare-config-stage"){
  let ok=command_success_from_args(["cp",work+"/candidate.json",args[5]]);
  fs.mkdir(args[5]+".section-cache",0700);
  fs.writefile(args[5]+".section-cache/Proxy.json",fail_ack?'{"rejected":true}':'{"new":true}');return ok;
 }
 if(index(["discard-config-stage","commit-config-stage","publish-section-cache","commit-ruleset-stage"],args[0])<0)die("unexpected cold mutation\n");
 let command=[LIB_DIR+"/xrust/runtime.uc"];for(let arg in args)push(command,arg);return module_success(command);
}
function service_state_success(args){
 if(index(["sing-box-service-running","sing-box-current-owned-service-runtime"],args[0])<0)die("cold service action\n");
 return module_success([getenv("FORKOP_STATE_UC"),args[0]]);
}
function current_proxy_outbounds_signature(p){return command_output_from_args(["sha256sum",p]);}
function subscription_prepare_cache_request(a,b,c){return {ok:true,updated:1,failed:0};}
function log_message(m,l){print(l+": "+m+"\n");}
function write_current_reload_state_clean(){return true;}
function schedule_automatic_latency_test(s){return true;}
function validation_failure_message(v){return "invalid";}
UC
for name in file_first_line_value subscription_apply_failure subscription_record_result subscription_hot_transition subscription_restore_selectors subscription_restore_runtime subscription_config_value subscription_runtime_change_check subscription_update_common_locked; do
    sed -n "/^function $name(/,/^}/p" "$FORKOP_LIB/components/updates.uc"
done
cat <<'UC'
let pid=trim(fs.readfile(work+"/pid"));
if(!command_success_from_args(["curl","-fsS","-X","PUT","--data-raw",'{"name":"b"}',"http://127.0.0.1:19097/proxies/Proxy"]))die("selection failed\n");
if(!subscription_update_common_locked(true,"Proxy",0))die("hot apply failed\n");
subscription_record_result(true,"Proxy");
let view=json(command_output_from_args(["curl","-fsS","http://127.0.0.1:19097/proxies"]));
if(view.proxies.Proxy.now!="b"||index(view.proxies.Proxy.all,"c")<0||trim(fs.readfile(work+"/pid"))!=pid||
 !read_json_file(SECTION_CACHE_DIR+"/Proxy.json").new)die("PID/selection/cache mismatch after hot apply\n");
print("PASS: subscription changed via hot reload; PID and manual choice preserved\n");
let previous=fs.readfile(work+"/active.json"),candidate=read_json_file(work+"/candidate.json");
candidate.outbounds[2].outbounds=["a","c"];fs.writefile(work+"/candidate.json",sprintf("%J",candidate));
fail_ack=true;
if(subscription_update_common_locked(true,"Proxy",0)||!ack_lost)die("missing acknowledgment was not exercised or accepted\n");
subscription_record_result(false,"Proxy");
let alert=read_json_file(SUBSCRIPTION_APPLY_ERROR_FILE);
if(fs.readfile(work+"/active.json")!=previous||alert.state!="previous"||alert.reason!="hot_apply_failed"||!read_json_file(SECTION_CACHE_DIR+"/Proxy.json").new)die("rollback/alert mismatch\n");
view=json(command_output_from_args(["curl","-fsS","http://127.0.0.1:19097/proxies"]));
if(view.proxies.Proxy.now!="b"||trim(fs.readfile(work+"/pid"))!=pid)die("rollback lost the process or removed manual selection\n");
print("PASS: failed acknowledgment rolled back configuration/UI cache and stored an explicit alert\n");
UC
} > "$WORK/check.uc"
ucode -L "$FORKOP_LIB" "$WORK/check.uc"
