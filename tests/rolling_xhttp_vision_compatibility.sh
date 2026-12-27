#!/bin/sh
# Standalone compatibility check with extracted Forkop libraries and Xrust ELF.
# Usage: sh rolling_xhttp_vision_compatibility.sh OLD_LIB NEW_LIB OLD_CORE NEW_CORE
# Requires ucode and the ordinary OpenWrt modules for generator.uc. Only
# temporary fixture files, xrust version and xrust check are used.
# Set FORKOP_TEST_EXTENDED_H2=1 for a candidate with strict request handling,
# Xray Multiplex, TLS groups and Xray DNS strategies (including split download).
set -eu
umask 077

test "$#" -eq 4 || { echo "Usage: $0 OLD_LIB NEW_LIB OLD_CORE NEW_CORE" >&2; exit 2; }
old_lib=$1 new_lib=$2 old_core=$3 new_core=$4
for lib in "$old_lib" "$new_lib"; do
    test -f "$lib/subscription/parser.uc" && test -f "$lib/xrust/generator.uc"
done
test -x "$old_core" && test -x "$new_core"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

export FORKOP_RUNTIME_STATE_DIR="$WORK/state" TMP_SUBSCRIPTION_FOLDER="$WORK/subs"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK/persistent"
export TMP_SING_BOX_FOLDER="$WORK/xrust" TMP_XRUST_FOLDER="$WORK/xrust" TMP_RULESET_FOLDER="$WORK/rules"
export FORKOP_UCI_STATE_FILE="$WORK/uci-fixture" FORKOP_LITE=0
test -n "$WORK"
: >"$FORKOP_UCI_STATE_FILE"
mkdir "$TMP_SUBSCRIPTION_FOLDER"
profile="$TMP_SUBSCRIPTION_FOLDER/probe-subscription-1"
printf 'https://fixture.invalid/subscription\n' >"$profile.url"
printf 'Happ\n' >"$profile.user_agent"
cat >"$WORK/fixture.json" <<'JSON'
{"settings":{".name":"settings",".type":"settings","dns_server":"127.0.0.1"},"section":[{".name":"probe",".type":"section","enabled":"1","action":"connection","subscription_urls":["https://fixture.invalid/subscription"],"subscription_url_settings":"{\"https://fixture.invalid/subscription\":{\"user_agent\":\"Happ\"}}"}]}
JSON

base='vless://00000000-0000-4000-8000-000000000001@proxy.audit.invalid:443?security=tls&type=tcp'
alias="$base&flow=xtls-rprx-vision-udp443"
printf '%s\n' "$base&flow=xtls-rprx-vision#ordinary" >"$WORK/ordinary"
printf '%s\n' "$alias#udp443" >"$WORK/udp443"
cat >"$WORK/xhttp.json" <<'JSON'
{"outbounds":[{"protocol":"vless","tag":"split","settings":{"address":"proxy.audit.invalid","port":443,"id":"00000000-0000-4000-8000-000000000001","encryption":"none"},"streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"alpn":["h2"]},"xhttpSettings":{"path":"/upload","mode":"stream-up","extra":{"h2Params":{"MaxReceiveBufferPerStream":65536},"downloadSettings":{"address":"download.audit.invalid","port":443,"network":"xhttp","security":"tls","tlsSettings":{"alpn":["h2"]},"xhttpSettings":{"path":"/download","h2Params":{"MaxReceiveBufferPerStream":131072}}}}}}}]}
JSON

fail() { printf '%s\n' "$*" >&2; exit 1; }
required_features='transport.xhttp.h2_params vless.vision.udp443'
old_banner=$("$old_core" version)
new_banner=$("$new_core" version)
for feature in $required_features; do
    case "$old_banner" in *"$feature"*) fail "Old core already advertises $feature" ;; esac
    case "$new_banner" in *"$feature"*) ;; *) fail "New core does not advertise $feature" ;; esac
done
printf 'Old core: %s\nNew core: %s\n' "$(printf '%s\n' "$old_banner" | sed -n 1p)" "$(printf '%s\n' "$new_banner" | sed -n 1p)"
sha256sum "$old_core" "$new_core"

normalize() {
    FORKOP_LIB="$1" ucode -L "$1" "$1/subscription/parser.uc" normalize-content-validated "$2" "$profile.json"
}

generate() (
    lib=$1 banner=$2 config=$3
    version=$(printf '%s\n' "$banner" | sed -n '1s/^xrust version //p')
    features=$(ucode -L "$lib" -e 'print(join(",", require("xrust.binary").xray_client_features(ARGV[0])));' "$banner")
    FORKOP_LIB="$lib" ucode -L "$lib" "$lib/xrust/generator.uc" generate-config-fixture \
        "$WORK/fixture.json" "$config" 127.0.0.1 0 1 '' "$version" 0 0 0 "$features"
)

check_params() {
    ucode -e '
        let config = json(require("fs").readfile(ARGV[0]));
        let nodes = filter(config.outbounds, o => o.type == "vless");
        assert(length(nodes) == 1, "expected one VLESS outbound");
        let transport = nodes[0].transport;
        let download = transport.download_settings;
        assert(download.server == "download.audit.invalid", "split download was lost");
        if (ARGV[1] == "yes") {
            assert(transport.h2_params.MaxReceiveBufferPerStream == 65536 &&
                download.transport.h2_params.MaxReceiveBufferPerStream == 131072, "bad per-endpoint windows");
        } else {
            assert(!exists(transport, "h2_params") && !exists(download.transport, "h2_params"),
                "old shell unexpectedly understands h2Params");
        }
    ' "$1" "$2"
}

check_flow() {
    ucode -e '
        let config = json(require("fs").readfile(ARGV[0]));
        let nodes = filter(config.outbounds, o => o.type == "vless");
        assert(length(nodes) == 1 && nodes[0].flow == ARGV[1], "flow was lost or rewritten");
    ' "$1" "$2"
}

case_rejected() {
    pattern=$1
    rm -f "$WORK/rejected.json"
    cp "$profile.json" "$WORK/cache-before"
    if generate "$new_lib" "$old_banner" "$WORK/rejected.json" >"$WORK/rejected.log" 2>&1; then
        fail "New shell allowed $pattern on the old core"
    fi
    grep -Fq "$pattern" "$WORK/rejected.log" || { cat "$WORK/rejected.log" >&2; exit 1; }
    test ! -e "$WORK/rejected.json"
    cmp "$WORK/cache-before" "$profile.json"
}

# Verify the common baseline, the compatibility limits of the old shell,
# and explicit diagnostics when only the shell has been upgraded.
normalize "$old_lib" "$WORK/ordinary"
generate "$old_lib" "$old_banner" "$WORK/ordinary-old-old.json"
check_flow "$WORK/ordinary-old-old.json" xtls-rprx-vision
"$old_core" check -c "$WORK/ordinary-old-old.json"
generate "$new_lib" "$old_banner" "$WORK/ordinary-new-old.json"
check_flow "$WORK/ordinary-new-old.json" xtls-rprx-vision
"$old_core" check -c "$WORK/ordinary-new-old.json"

normalize "$old_lib" "$WORK/xhttp.json"
generate "$old_lib" "$new_banner" "$WORK/xhttp-old-new.json"
check_params "$WORK/xhttp-old-new.json" no
"$new_core" check -c "$WORK/xhttp-old-new.json"
if FORKOP_LIB="$old_lib" ucode -L "$old_lib" "$old_lib/subscription/parser.uc" share-link-outbound "$alias" udp443 >"$WORK/old-alias.json"; then
    fail 'Old shell unexpectedly recognizes the explicit Vision UDP/443 URI'
fi

normalize "$new_lib" "$WORK/xhttp.json"
case_rejected 'XHTTP h2Params requires an updated Xrust core'
generate "$new_lib" "$new_banner" "$WORK/xhttp-new-new.json"
check_params "$WORK/xhttp-new-new.json" yes
"$new_core" check -c "$WORK/xhttp-new-new.json"

if [ "${FORKOP_TEST_EXTENDED_H2:-0}" = 1 ]; then
    sed 's/"MaxReceiveBufferPerStream":65536/"MaxReceiveBufferPerStream":65536,"MaxConcurrentStreams":-1,"PermitProhibitedCipherSuites":true,"StrictMaxConcurrentRequests":true/' \
        "$WORK/xhttp.json" >"$WORK/xhttp-extended.json"
    normalize "$new_lib" "$WORK/xhttp-extended.json"
    generate "$new_lib" "$new_banner" "$WORK/xhttp-extended-new-new.json"
    ucode -e '
        let config = json(require("fs").readfile(ARGV[0]));
        let outbound = filter(config.outbounds, o => o.type == "vless")[0];
        let params = outbound?.transport?.h2_params;
        assert(params?.MaxConcurrentStreams == -1 && params.PermitProhibitedCipherSuites === true &&
            params.StrictMaxConcurrentRequests === true, "extended HTTP/2 settings were lost");
    ' "$WORK/xhttp-extended-new-new.json"
    "$new_core" check -c "$WORK/xhttp-extended-new-new.json"

    for feature in outbound.vless.xray-multiplex tls.curve-preferences outbound.xray-domain-strategy; do
        case "$new_banner" in *"$feature"*) ;; *) fail "New core does not advertise $feature" ;; esac
    done
    cat >"$WORK/xray-options.json" <<'JSON'
{"outbounds":[{"protocol":"vless","tag":"extended","settings":{"address":"proxy.audit.invalid","port":443,"id":"00000000-0000-4000-8000-000000000001","encryption":"none","multiplex":{"maxInnerConns":4,"maxReuseTimes":32,"xudpMaxInnerConns":8,"xudpMaxReuseTimes":64,"xudpProxyUDP443":"skip"}},"streamSettings":{"network":"xhttp","security":"tls","tlsSettings":{"alpn":["h2"],"fingerprint":"unsafe","curvePreferences":["CurveP256","X25519"]},"sockopt":{"domainStrategy":"ForceIPv4","penetrate":false},"xhttpSettings":{"path":"/upload","mode":"stream-up","downloadSettings":{"address":"download.audit.invalid","port":443,"network":"xhttp","security":"tls","tlsSettings":{"alpn":["h2"],"fingerprint":"unsafe","curvePreferences":["CurveP384"]},"sockopt":{"domainStrategy":"ForceIPv6"},"xhttpSettings":{"path":"/download"}}}}}]}
JSON
    sed 's/"penetrate":false/"penetrate":true/' "$WORK/xray-options.json" >"$WORK/xray-options-penetrate.json"
    for variant in xray-options xray-options-penetrate; do
        want_download=ForceIPv6
        [ "$variant" = xray-options ] || want_download=ForceIPv4
        normalize "$new_lib" "$WORK/$variant.json"
        case_rejected 'VLESS settings.multiplex requires an updated Xrust core'
        generate "$new_lib" "$new_banner" "$WORK/$variant.new.json"
        ucode -e '
            let config = json(require("fs").readfile(ARGV[0]));
            let nodes = filter(config.outbounds, o => o.type == "vless");
            assert(length(nodes) == 1, "expected one VLESS outbound");
            let node = nodes[0], down = node.transport.download_settings;
            let mux = node.xray_multiplex;
            assert(mux.maxInnerConns == 4 && mux.maxReuseTimes == 32 && mux.xudpMaxInnerConns == 8 &&
                mux.xudpMaxReuseTimes == 64 && mux.xudpProxyUDP443 == "skip" && node.multiplex == null,
                "Xray Multiplex options were lost or converted");
            assert(node.tls.utls == null && down.tls.utls == null &&
                join(",", node.tls.curve_preferences) == "p256,x25519" &&
                join(",", down.tls.curve_preferences) == "p384", "split TLS groups were lost or mixed");
            assert(node.xray_domain_strategy == "ForceIPv4" && down.xray_domain_strategy == ARGV[1] &&
                node.domain_strategy == null, "split DNS strategy was lost or inherited incorrectly");
        ' "$WORK/$variant.new.json" "$want_download"
        "$new_core" check -c "$WORK/$variant.new.json"
    done
fi

normalize "$new_lib" "$WORK/udp443"
case_rejected 'VLESS Vision UDP/443 requires an updated Xrust core'
generate "$new_lib" "$new_banner" "$WORK/vision-new-new.json"
check_flow "$WORK/vision-new-new.json" xtls-rprx-vision-udp443
"$new_core" check -c "$WORK/vision-new-new.json"
echo 'Rolling shell/core compatibility passed'
