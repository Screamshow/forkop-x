#!/bin/sh
# Exercise XHTTP h2Params and explicit Vision UDP/443 through Forkop imports.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export FORKOP_LIB="$ROOT/forkop/files/usr/lib" FORKOP_RUNTIME_STATE_DIR="$WORK/state"
export TMP_SUBSCRIPTION_FOLDER="$WORK/cache" TMP_SING_BOX_FOLDER="$WORK/xrust"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK/persistent" TMP_RULESET_FOLDER="$WORK/rules"
ucode -L "$FORKOP_LIB" "$ROOT/tests/subscription_xhttp_h2.uc" "$WORK"

mkdir "$TMP_SUBSCRIPTION_FOLDER"
profile="$TMP_SUBSCRIPTION_FOLDER/probe-subscription-1"
cp "$WORK/output.json" "$profile.json"
printf 'https://fixture.invalid/subscription\n' >"$profile.url"
printf 'Happ\n' >"$profile.user_agent"
cat >"$WORK/fixture.json" <<'JSON'
{"settings":{".name":"settings",".type":"settings","dns_server":"127.0.0.1"},"section":[{".name":"probe",".type":"section","enabled":"1","action":"connection","subscription_urls":["https://fixture.invalid/subscription"],"subscription_url_settings":"{\"https://fixture.invalid/subscription\":{\"user_agent\":\"Happ\"}}"}]}
JSON

generate() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/xrust/generator.uc" generate-config-fixture \
        "${3:-$WORK/fixture.json}" "$1" 127.0.0.1 0 1 '' 0.0.74 0 0 0 "$2"
}
if generate "$WORK/old-config.json" 'transport.xhttp.split' >"$WORK/old.log" 2>&1; then
    echo 'Generated a changed configuration with an incompatible Xrust' >&2
    exit 1
fi
grep -q 'XHTTP h2Params requires an updated Xrust core' "$WORK/old.log"
test ! -e "$WORK/old-config.json"
cmp "$WORK/output.json" "$profile.json"

generate "$WORK/config.json" 'transport.xhttp.split,transport.xhttp.h2_params'
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let nodes = filter(config.outbounds, o => o.type == "vless");
    assert(length(nodes) == 1, "wrong generated outbound set");
    let transport = nodes[0].transport;
    assert(transport.h2_params.MaxReceiveBufferPerStream == 1048576 &&
        transport.download_settings.transport.h2_params.MaxReceiveBufferPerStream == 32768,
        "generation lost or merged HTTP/2 settings");
' "$WORK/config.json"
echo 'Generated Xrust receives separate HTTP/2 settings and refuses older cores'

cp "$WORK/native-old-cache.json" "$profile.json"
generate "$WORK/default-config.json" 'transport.xhttp.split'
check_no_h2_options() {
    ucode -e '
        let config = json(require("fs").readfile(ARGV[0]));
        let nodes = filter(config.outbounds, o => o.type == "vless");
        assert(length(nodes) == 1, "wrong generated outbound set");
        let transport = nodes[0].transport;
        assert(!exists(transport, "h2_params") && !exists(transport.download_settings.transport, "h2_params"),
            "neutral HTTP/2 options reached the old core");
    ' "$1"
}
check_no_h2_options "$WORK/default-config.json"
cmp "$WORK/native-old-cache.json" "$profile.json"
ucode -e '
    let fs = require("fs");
    let input = json(fs.readfile(ARGV[0]));
    let node = json(fs.readfile(ARGV[1])).outbounds[0];
    delete input.section[0].subscription_urls;
    delete input.section[0].subscription_url_settings;
    input.section[0].outbound_jsons = [sprintf("%J", node)];
    print(sprintf("%J", input));
' "$WORK/fixture.json" "$WORK/native-old-cache.json" >"$WORK/native-fixture.json"
generate "$WORK/native-config.json" 'transport.xhttp.split' "$WORK/native-fixture.json"
check_no_h2_options "$WORK/native-config.json"

cp "$WORK/uri-legacy-cache.json" "$profile.json"
if generate "$WORK/rejected-uri-cache.json" 'transport.xhttp.split' >"$WORK/uri-cache.log" 2>&1; then
    echo 'Allowed repaired URI settings on an incompatible Xrust' >&2
    exit 1
fi
grep -q 'XHTTP h2Params requires an updated Xrust core' "$WORK/uri-cache.log"
test ! -e "$WORK/rejected-uri-cache.json"
generate "$WORK/repaired-uri-cache.json" 'transport.xhttp.split,transport.xhttp.h2_params'
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let nodes = filter(config.outbounds, o => o.type == "vless");
    assert(length(nodes) == 1, "wrong generated outbound set for URI cache");
    let transport = nodes[0].transport;
    assert(transport.h2_params.MaxReceiveBufferPerStream == 1048576 &&
        transport.download_settings.transport.h2_params.MaxReceiveBufferPerStream == 32768,
        "repaired URI settings did not reach Xrust");
' "$WORK/repaired-uri-cache.json"
cmp "$WORK/uri-legacy-cache.json" "$profile.json"

for pair in 'ipv4_only 192.0.2.1' 'ipv6_only 2001:db8::1'; do
    strategy=${pair%% *}
    address=${pair#* }
    cp "$WORK/literal-$strategy.json" "$profile.json"
    generate "$WORK/literal-config.json" ''
    ucode -e '
        let config = json(require("fs").readfile(ARGV[0]));
        let nodes = filter(config.outbounds, o => o.type == "vless");
        assert(length(nodes) == 1 && nodes[0].domain_strategy == ARGV[1] &&
            nodes[0].server == ARGV[2] && nodes[0].domain_resolver == null,
            "literal strategy changed the runtime endpoint or DNS policy");
    ' "$WORK/literal-config.json" "$strategy" "$address"
done

# The HTTP fixture returns local files and records every attempted profile.
export WORK PATH="$WORK/bin:$PATH" FORKOP_XRUST_BIN="$WORK/bin/xrust"
export FORKOP_UCI_STATE_FILE="$WORK/uci.state"
mkdir "$WORK/bin"
cat >"$WORK/bin/curl" <<'SH'
#!/bin/sh
set -eu
echo attempt >>"$WORK/attempts"
while [ "$#" -gt 0 ]; do
    case "$1" in
        -D) printf 'HTTP/1.1 200 OK\r\n\r\n' >"$2"; shift ;;
        -o) cp "$WORK/body" "$2"; shift ;;
    esac
    shift
done
SH
cat >"$WORK/bin/xrust" <<'SH'
#!/bin/sh
printf 'xrust version 0.0.74\n'
test -f "$WORK/feature" && cat "$WORK/feature"
exit 0
SH
printf '#!/bin/sh\necho "$@" >>"$WORK/cache.log"\n' >"$WORK/bin/logger"
chmod 700 "$WORK/bin/curl" "$WORK/bin/xrust" "$WORK/bin/logger"
cat >"$FORKOP_UCI_STATE_FILE" <<'UCI'
forkop.settings=settings
forkop.probe=section
forkop.probe.action=connection
forkop.probe.enabled=1
forkop.first=subscription_url
forkop.first.section=probe
forkop.first.url=https://fixture.invalid/subscription
UCI
update() {
    : >"$WORK/attempts"
    : >"$WORK/cache.log"
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" update-request 1 probe 1 1
}

cp "$WORK/input.json" "$WORK/body"
rm "$profile.json" "$profile.url" "$profile.user_agent"
result=$(update)
test "$result" = "$(printf '0\t1\t0\t0')"
test ! -e "$profile.json"
grep -q 'XHTTP h2Params requires an updated Xrust core' "$WORK/cache.log" || { cat "$WORK/cache.log" >&2; exit 1; }
test "$(wc -l <"$WORK/attempts")" -eq 1
printf 'Features: transport.xhttp.h2_params transport.xhttp.split\n' >"$WORK/feature"
result=$(update)
test "$result" = "$(printf '1\t0\t0\t0')"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" finish-source-update commit
cp "$profile.json" "$WORK/accepted"
sed 's/1048576/1048577/' "$WORK/input.json" >"$WORK/body"
result=$(update)
test "$result" = "$(printf '1\t0\t0\t0')"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" finish-source-update commit
if cmp -s "$WORK/accepted" "$profile.json"; then
    echo 'Single-field refresh did not change the cache' >&2
    exit 1
fi
cp "$profile.json" "$WORK/accepted"
sed 's/1048576/"bad"/' "$WORK/input.json" >"$WORK/body"
result=$(update)
test "$result" = "$(printf '0\t1\t0\t0')"
test "$(wc -l <"$WORK/attempts")" -eq 1
grep -q 'XHTTP h2Params.MaxReceiveBufferPerStream must be an integer' "$WORK/cache.log"
cmp "$WORK/accepted" "$profile.json"
echo 'Rejected first import and incompatible refresh preserve route and cache'

cp "$WORK/vision-feed" "$WORK/body"
result=$(update)
test "$result" = "$(printf '0\t1\t0\t0')"
test "$(wc -l <"$WORK/attempts")" -eq 1
grep -q 'VLESS Vision UDP/443 requires an updated Xrust core' "$WORK/cache.log"
cmp "$WORK/accepted" "$profile.json"
printf 'Features: transport.xhttp.h2_params transport.xhttp.split vless.vision.udp443\n' >"$WORK/feature"
mkdir "$WORK/prefetch"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" prefetch-direct 1 probe 1 "$WORK/prefetch"
rm "$WORK/feature"
result=$(ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" update-request 1 probe 1 1 "$WORK/prefetch")
test "$result" = "$(printf '0\t1\t0\t0')"
cmp "$WORK/accepted" "$profile.json"

printf 'Features: vless.vision.udp443\n' >"$WORK/feature"
result=$(update)
test "$result" = "$(printf '1\t0\t0\t0')"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" finish-source-update commit
if generate "$WORK/old-vision-config.json" '' >"$WORK/old-vision.log" 2>&1; then
    echo 'Generated a different Vision route with an incompatible Xrust' >&2
    exit 1
fi
grep -q 'VLESS Vision UDP/443 requires an updated Xrust core' "$WORK/old-vision.log"
test ! -e "$WORK/old-vision-config.json"
generate "$WORK/vision-config.json" 'vless.vision.udp443'
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let flows = map(filter(config.outbounds, o => o.type == "vless"), o => o.flow);
    assert(length(flows) == 2 && index(flows, "xtls-rprx-vision") >= 0 &&
        index(flows, "xtls-rprx-vision-udp443") >= 0, "generation lost or mixed Vision flow names");
' "$WORK/vision-config.json"
echo 'Explicit Vision UDP/443 survived import, refresh and generation with a capable core'

ucode -e '
    let fs = require("fs");
    let input = json(fs.readfile(ARGV[0]));
    let links = split(fs.readfile(ARGV[1]), "\n");
    delete input.section[0].subscription_urls;
    delete input.section[0].subscription_url_settings;
    input.section[0].selector_proxy_links = [links[1]];
    print(sprintf("%J", input));
' "$WORK/fixture.json" "$WORK/vision-feed" >"$WORK/manual-vision.json"
if generate "$WORK/rejected-manual-vision.json" '' "$WORK/manual-vision.json" >"$WORK/manual-vision.log" 2>&1; then
    echo 'Allowed manual Vision UDP/443 with an incompatible Xrust' >&2
    exit 1
fi
grep -q 'VLESS Vision UDP/443 requires an updated Xrust core' "$WORK/manual-vision.log"
generate "$WORK/manual-vision-config.json" 'vless.vision.udp443' "$WORK/manual-vision.json"
ucode -e '
    let config = json(require("fs").readfile(ARGV[0]));
    let nodes = filter(config.outbounds, o => o.type == "vless");
    assert(length(nodes) == 1 && nodes[0].flow == "xtls-rprx-vision-udp443", "manual flow lost");
' "$WORK/manual-vision-config.json"

cp "$profile.json" "$WORK/accepted-vision"
printf 'https://fixture.invalid/subscription\n' >"$profile.url"
printf 'Happ\n' >"$profile.user_agent"
features='transport.xhttp.split,outbound.vless.xray-multiplex,tls.curve-preferences,outbound.xray-domain-strategy'
for test_case in mux curves domain download-domain; do
    cp "$WORK/extended-$test_case.json" "$profile.json"
    if generate "$WORK/rejected-$test_case.conf.json" 'transport.xhttp.split' >"$WORK/extended-old.log" 2>&1; then
        echo "Allowed $test_case profile on an incompatible Xrust" >&2
        exit 1
    fi
    case "$test_case" in
        mux) diagnostic='VLESS settings.multiplex requires an updated Xrust core' ;;
        curves) diagnostic='TLS curve preferences require an updated Xrust core' ;;
        domain) diagnostic='sockopt.domainStrategy requires an updated Xrust core' ;;
        download-domain) diagnostic='sockopt.domainStrategy on the download connection requires an updated Xrust core' ;;
    esac
    grep -Fq "$diagnostic" "$WORK/extended-old.log" || { cat "$WORK/extended-old.log" >&2; exit 1; }
    test ! -e "$WORK/rejected-$test_case.conf.json"
    cmp "$WORK/extended-$test_case.json" "$profile.json"
    generate "$WORK/extended-$test_case.conf.json" "$features"
    ucode -e '
        let config = json(require("fs").readfile(ARGV[0]));
        let nodes = filter(config.outbounds, o => o.type == "vless");
        assert(length(nodes) == 1, "wrong generated extended outbound set");
        let node = nodes[0];
        switch (ARGV[1]) {
        case "mux":
            assert(node.xray_multiplex.maxInnerConns == 4 && node.xray_multiplex.xudpMaxInnerConns == 8,
                "multiplex limits lost in native config");
            break;
        case "curves":
            assert(join(",", node.tls.curve_preferences) == "p256,p384,x25519,x25519mlkem768",
                "TLS groups lost in native config");
            break;
        case "domain":
            assert(node.xray_domain_strategy == "ForceIPv4" && node.domain_strategy == null,
                "DNS choice changed in native config");
            break;
        case "download-domain":
            assert(node.xray_domain_strategy == null &&
                node.transport.download_settings.xray_domain_strategy == "ForceIPv6",
                "download DNS choice missing or applied to upload");
        }
    ' "$WORK/extended-$test_case.conf.json" "$test_case"
done
cp "$WORK/accepted-vision" "$profile.json"

printf 'Features: transport.xhttp.split outbound.vless.xray-multiplex tls.curve-preferences outbound.xray-domain-strategy\n' >"$WORK/feature"
cp "$WORK/extended-mux.json" "$WORK/body"
result=$(update)
test "$result" = "$(printf '1\t0\t0\t0')"
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/subscription/cache.uc" finish-source-update commit
cp "$profile.json" "$WORK/accepted-native"
for test_case in curve-p521 curve-bad curve-hybrid download-p521 download-bad download-hybrid \
    mux-native mux-range mux-encoding domain-invalid domain-conflict domain-bind download-domain download-domain-conflict; do
    cp "$WORK/rejected-$test_case.json" "$WORK/body"
    result=$(update)
    test "$result" = "$(printf '0\t1\t0\t0')"
    test "$(wc -l <"$WORK/attempts")" -eq 1
    case "$test_case" in
        *hybrid) diagnostic='TLS curve preferences have no TLS 1.2 group' ;;
        curve-*|download-p521|download-bad) diagnostic='TLS curve preferences have an unsupported group' ;;
        mux-*) diagnostic='VLESS settings.multiplex' ;;
        *) diagnostic='sockopt.domainStrategy' ;;
    esac
    grep -Fq "$diagnostic" "$WORK/cache.log"
    cmp "$WORK/accepted-native" "$profile.json"
done
echo 'Multiplex, TLS groups and DNS strategies pass gating and invalid native refreshes keep the working cache'
