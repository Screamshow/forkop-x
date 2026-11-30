#!/bin/sh
# Subscriptions import URLTest groups by default and honor explicit settings.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LIB=${FORKOP_LIB:-$ROOT/forkop/files/usr/lib}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/cache"
cat >"$WORK/check.uc" <<'UC'
let fs=require("fs"), work=ARGV[0], lib=ARGV[1];
function expect(ok,why){if(!ok)die(why+"\n");}
function quote(v){return "'"+replace(""+v,/'/g,"'\\''")+"'";}
let uuid="00000000-0000-4000-8000-000000000001";
// The agent Forkop X sends is INCY with its own version; a fixture that
// configures one explicitly uses that shape and not another client's.
let agent="INCY/2.5.0";
function node(tag,port){return {type:"vless",tag,remark:tag,server:"127.0.0.1",server_port:port,uuid,
 tls:{enabled:true,server_name:"localhost"}};}
// A plain node, a provider balancer and the two technical nodes it owns: a
// feed carries all three, and the individual nodes remain usable when the
// group is disabled.
let feed={outbounds:[node("Plain Node",443),node("Member A",444),node("Member B",445),
 {type:"urltest",tag:"Provider Balancer",remark:"Provider Balancer",
  outbounds:["Member A","Member B"],__forkop_allow_group:true}]};
let settings={".name":"settings",".type":"settings",dns_server:"1.1.1.1"};

// `option` is "" for a subscription that never carried the setting.
function run(url,option,label){
 for(let suffix in ["url","user_agent","hwid"])
  fs.writefile(work+"/cache/probe-subscription-1."+suffix,suffix=="url"?url:suffix=="user_agent"?agent:"");
 fs.writefile(work+"/cache/probe-subscription-1.json",sprintf("%J",feed));
 let per_url={};
 per_url[url]={user_agent:agent};
 if(option!="")per_url[url].include_urltest_groups=option;
 let section={".name":"probe",".type":"section",enabled:"1",action:"connection",
  subscription_urls:[url],subscription_url_settings:sprintf("%J",per_url)};
 fs.writefile(work+"/fixture.json",sprintf("%J",{settings,section:[section]}));
 let args=["env","TMP_SUBSCRIPTION_FOLDER="+work+"/cache","FORKOP_RUNTIME_STATE_DIR="+work+"/state",
  "TMP_SING_BOX_FOLDER="+work+"/singbox","FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="+work+"/persistent",
  "FORKOP_LIB="+lib,"ucode","-L",lib,lib+"/xrust/generator.uc","generate-config-fixture",
  work+"/fixture.json",work+"/generated.json","127.0.0.1","0","1","","0.0.28"];
 let log=work+"/generation.log";
 expect(system(join(" ",map(args,quote))+" >"+quote(log)+" 2>&1")==0,
  label+": generation failed: "+(fs.readfile(log)||""));
 let tags={};
 for(let o in json(fs.readfile(work+"/generated.json")).outbounds)tags[""+o.tag]=""+o.type;
 return tags;
}

function seen(tags,text){for(let tag in keys(tags))if(index(tag,text)>=0)return true;return false;}

for (let url in ["https://feed.example/test", "https://subscription.test/sub/token"]) {
 for (let option in ["", "0", "1"]) {
  let label=url+" include_urltest_groups="+option;
  let t=run(url,option,label);
  expect(seen(t,"Provider Balancer")===(option!="0"),label+": unexpected URLTest group: "+sprintf("%J",t));
  expect(seen(t,"Member "),label+": lost the group's members: "+sprintf("%J",t));
  expect(seen(t,"Plain Node"),label+": lost its plain node: "+sprintf("%J",t));
 }
}

print("Subscription URLTest groups: enabled by default and controlled by the per-URL setting\n");
UC
ucode -L "$LIB" "$WORK/check.uc" "$WORK" "$LIB"
