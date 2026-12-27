#!/bin/sh
# Isolated loopback traffic test on the existing OpenWrt VMware VMs.
# FORKOP_TEST_VM=1 FORKOP_TEST_XRAY=/tmp/lab/xray sh tests/reality_xhttp_vm.sh
# Use the installed Xrust Full and a staged Xray reference (26.12.22).
# FORKOP_XHTTP_PROFILE=v2 exercises query placement. To check TCP instead,
# set FORKOP_REALITY_CLASSIC=1 and FORKOP_REALITY_PREFERENCE=.
set -eu
umask 077
[ "${FORKOP_TEST_VM:-}" = 1 ] && ubus call system board | grep -qi VMware || exit 1
CORE=${FORKOP_TEST_CORE:-/usr/bin/xrust}
XRAY=${FORKOP_TEST_XRAY:?stage the Xray reference binary and set FORKOP_TEST_XRAY}
LIB=${FORKOP_LIB:-/usr/lib/forkop}
[ -x "$XRAY" ] && [ -f "$LIB/xrust/generator.uc" ] || exit 1
banner=$("$CORE" version)
version=$(printf '%s\n' "$banner" | sed -n 's/^xrust version //p')
[ -n "$version" ] && printf '%s\n' "$banner" | grep -Eq '^Features: (.*,)?transport\.xhttp(,|$)' || exit 1
if printf '%s\n' "$banner" | grep -q '^Edition: lite'; then exit 1; fi
export FORKOP_REALITY_PREFERENCE=${FORKOP_REALITY_PREFERENCE-true}
case "${FORKOP_XHTTP_PROFILE:-v1}" in v1|v2) ;; *) exit 1 ;; esac
case "$FORKOP_REALITY_PREFERENCE" in true|false|'') ;; *) exit 1 ;; esac
LAB=$(mktemp -d /tmp/forkop-reality.XXXXXX)
PIDS=""
stop_lab() {
    for pid in $PIDS; do kill "$pid" 2>/dev/null || true; done
    for pid in $PIDS; do wait "$pid" 2>/dev/null || true; done
    PIDS=""
}
trap 'stop_lab; rm -rf "$LAB"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
export FORKOP_RUNTIME_STATE_DIR="$LAB/runtime"
export TMP_SING_BOX_FOLDER="$LAB/xrust"
export TMP_RULESET_FOLDER="$LAB/rulesets"
export TMP_SUBSCRIPTION_FOLDER="$LAB/subscriptions"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$LAB/persistent"
mkdir -p "$LAB/www"
if command -v apk >/dev/null; then apk list --installed > "$LAB/packages.before";
else opkg list-installed > "$LAB/packages.before"; fi
sha256sum /etc/config/forkop > "$LAB/config.before"
/etc/init.d/forkop status > "$LAB/service.before"
/etc/init.d/forkop enabled && echo 1 > "$LAB/enabled.before" || echo 0 > "$LAB/enabled.before"
printf 'Forkop-Reality-xHTTP-OK-%s\n' "$$" > "$LAB/www/index.html"
# uhttpd requires the public read bit even in this private test directory.
chmod 644 "$LAB/www/index.html"
"$XRAY" tls cert -domain=example.test -json=false -file="$LAB/target"
"$XRAY" x25519 > "$LAB/reality-keypair.txt"
cat > "$LAB/build.uc" <<'EOF'
let fs=require("fs");
let root=ARGV[0];
let keys=fs.readfile(root+"/reality-keypair.txt");
function key(labels) {
    for(let line in split(keys,"\n"))
        for(let label in labels)
            if(substr(line,0,length(label))==label) return trim(substr(line,length(label)));
    die("missing test key");
}
let private_key=key(["PrivateKey:", "Private key:"]);
let public_key=key(["Password (PublicKey):", "Password:", "PublicKey:", "Public key:"]);
function write(name,value) {fs.writefile(root+"/"+name,sprintf("%J",value));}
let uuid="00000000-0000-4000-8000-000000000001";
let profile=getenv("FORKOP_XHTTP_PROFILE") || "v1";
let extra_settings=profile=="v2" ? {
    uplinkHTTPMethod:"GET",sessionPlacement:"query",sessionKey:"auth",seqPlacement:"query",seqKey:"offset",
    uplinkDataPlacement:"body",uplinkChunkSize:"65536-65536",sessionIDLength:"16-32",
    xPaddingBytes:"100-1000",scMaxBufferedPosts:9,scMaxEachPostBytes:65536,
    scMinPostsIntervalMs:"60-75",scStreamUpServerSecs:"75-210"
} : {
    uplinkHTTPMethod:"GET",sessionPlacement:"header",sessionKey:"X-Probe-Session",
    seqPlacement:"cookie",seqKey:"part_index",uplinkDataPlacement:"header",uplinkDataKey:"X-Media-Data",
    xPaddingBytes:"96-1040",xPaddingObfsMode:true,xPaddingKey:"_t",xPaddingHeader:"X-Media-Token",
    xPaddingPlacement:"queryInHeader",xPaddingMethod:"tokenish",sessionIDTable:"Base62",
    sessionIDLength:"16-32",uplinkChunkSize:0,scMaxEachPostBytes:32768,scMaxBufferedPosts:9
};
extra_settings.sessionIDPlacement=extra_settings.sessionPlacement;
extra_settings.sessionIDKey=extra_settings.sessionKey;
if (getenv("FORKOP_TEST_EXTENDED_H2")=="1")
    extra_settings.h2Params={MaxReceiveBufferPerStream:1048576,MaxReceiveBufferPerConnection:8388608,
        StrictMaxConcurrentRequests:true,MaxConcurrentStreams:19,PermitProhibitedCipherSuites:true};
// Keep the Reality target local. Xray also supplies the TLS listener so
// the client under test needs no server features or certificate generator.
let target={listen:"127.0.0.1",port:18443,protocol:"vless",
    settings:{clients:[{id:uuid}],decryption:"none"},streamSettings:{security:"tls",
        tlsSettings:{serverName:"example.test",certificates:[{
            certificateFile:root+"/target.crt",keyFile:root+"/target.key"}]}}};
let classic=getenv("FORKOP_REALITY_CLASSIC")=="1";
let direct={protocol:"freedom",tag:"direct"};
if(!classic) direct.settings={finalRules:[{action:"allow",ip:["127.0.0.1"],port:18090}]};
write("server.json",{log:{loglevel:"debug"},inbounds:[{listen:"127.0.0.1",port:19443,protocol:"vless",
    settings:{clients:[{id:uuid}],decryption:"none"},streamSettings:{network:classic?"tcp":"xhttp",security:"reality",
        realitySettings:{show:true,target:"127.0.0.1:18443",serverNames:["example.test"],privateKey:private_key,shortIds:["0123456789abcdef"]},
        xhttpSettings:{path:"/probe",mode:"packet-up",extra:extra_settings}}},target],outbounds:[direct]});
let extra="";let extra_json=sprintf("%J",extra_settings);
for(let i=0;i<length(extra_json);i++)extra+=sprintf("%%%02X",ord(substr(extra_json,i,1)));
let link="vless://"+uuid+"@127.0.0.1:19443?encryption=none&type=xhttp&mode=packet-up&security=reality&pbk="+
    public_key+"&sid=0123456789abcdef&sni=example.test&fp=chrome&path=%2Fprobe&extra="+extra;
if(classic) link=replace(link,"type=xhttp","type=tcp");
let reality_preference = getenv("FORKOP_REALITY_PREFERENCE") || "";
if (reality_preference == "true" || reality_preference == "false")
    link += "&support_x25519mlkem768=" + reality_preference;
write("fixture.json",{settings:{".name":"settings",".type":"settings",dns_server:"1.1.1.1"},section:[{
    ".name":"probe",".type":"section",enabled:"1",action:"connection",selector_proxy_links:[link]}]});
EOF
ucode "$LAB/build.uc" "$LAB"
features=""
if [ "${FORKOP_TEST_EXTENDED_H2:-0}" = 1 ]; then
    features=$(ucode -L "$LIB" -e 'print(join(",", require("xrust.binary").xray_client_features(ARGV[0])));' "$banner")
fi
FORKOP_LIB="$LIB" ucode -L "$LIB" "$LIB/xrust/generator.uc" generate-config-fixture \
    "$LAB/fixture.json" "$LAB/generated.json" 127.0.0.1 0 1 '' "$version" 0 0 0 "$features"
cat > "$LAB/client.uc" <<'EOF'
let fs=require("fs");let root=ARGV[0];let c=json(fs.readfile(root+"/generated.json"));
let outbound;
for(let o in c.outbounds) if(o.type=="vless") outbound=o;
let preference=getenv("FORKOP_REALITY_PREFERENCE") || "";
if(outbound==null) die("VLESS outbound missing");
if(getenv("FORKOP_TEST_EXTENDED_H2")=="1") {
    let h=outbound.transport?.h2_params;
    if(h?.MaxReceiveBufferPerStream!==1048576 || h.MaxReceiveBufferPerConnection!==8388608 ||
        h.StrictMaxConcurrentRequests!==true || h.MaxConcurrentStreams!==19 ||
        h.PermitProhibitedCipherSuites!==true) die("explicit HTTP/2 settings missing");
}
if(preference=="") {
    if(exists(outbound.tls.reality,"support_x25519mlkem768")) die("Reality preference was forced");
}
else if(outbound.tls.reality.support_x25519mlkem768!==(preference=="true")) die("Explicit Reality preference changed");
if(getenv("FORKOP_REALITY_CLASSIC")!="1" && (outbound.transport.type!="xhttp"||
    outbound.transport.mode!="packet-up"||outbound.transport.uplink_http_method!="GET"||
    outbound.transport.seq_key!=(getenv("FORKOP_XHTTP_PROFILE")=="v2"?"offset":"part_index")||
    outbound.transport.sc_max_buffered_posts!=9)) die("generated fields missing");
outbound.tag="proxy";
fs.writefile(root+"/client.json",sprintf("%J",{log:{level:"debug"},inbounds:[{type:"socks",listen:"127.0.0.1",listen_port:19444}],
    outbounds:[outbound],route:{final:"proxy"}}));
EOF
ucode "$LAB/client.uc" "$LAB"
"$CORE" check -c "$LAB/client.json"
"$XRAY" run -test -config "$LAB/server.json" > "$LAB/server-check.log" 2>&1
uhttpd -f -p 127.0.0.1:18090 -h "$LAB/www" > "$LAB/http.log" 2>&1 & PIDS="$PIDS $!"
"$XRAY" run -config "$LAB/server.json" > "$LAB/server.log" 2>&1 & PIDS="$PIDS $!"
"$CORE" run -c "$LAB/client.json" > "$LAB/client.log" 2>&1 & PIDS="$PIDS $!"
sleep 2
for pid in $PIDS; do kill -0 "$pid"; done
curl -fsS --max-time 20 --noproxy '' --socks5-hostname 127.0.0.1:19444 http://127.0.0.1:18090/ > "$LAB/result.txt"
cmp "$LAB/www/index.html" "$LAB/result.txt"
if [ "${FORKOP_REALITY_PREFERENCE:-}" = true ] && [ "${FORKOP_REALITY_CLASSIC:-}" != 1 ]; then
    grep -q 'is using X25519MLKEM768.*true' "$LAB/server.log"
fi
stop_lab
if command -v apk >/dev/null; then apk list --installed > "$LAB/packages.after";
else opkg list-installed > "$LAB/packages.after"; fi
sha256sum /etc/config/forkop > "$LAB/config.after"
/etc/init.d/forkop status > "$LAB/service.after"
/etc/init.d/forkop enabled && echo 1 > "$LAB/enabled.after" || echo 0 > "$LAB/enabled.after"
for state in packages config service enabled; do cmp "$LAB/$state.before" "$LAB/$state.after"; done
echo "Reality traffic passed (classic=${FORKOP_REALITY_CLASSIC:-0}, preference=${FORKOP_REALITY_PREFERENCE:-unspecified}, profile=${FORKOP_XHTTP_PROFILE:-v1}); original VM state unchanged"
