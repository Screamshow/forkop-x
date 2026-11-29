#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
FULL=${FORKOP_LIB:-$ROOT/forkop/files/usr/lib}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
LITE=$WORK/lib
cp -R "$FULL" "$LITE"
sed 's/__COMPILED_EDITION_VARIABLE__/lite/g' "$FULL/core/constants.uc" >"$LITE/core/constants.uc"
export FORKOP_RUNTIME_STATE_DIR="$WORK/state"
export TMP_SING_BOX_FOLDER="$WORK/xrust"

case_fixture() {
    ucode -e '
        let fs = require("fs"), protocol = ARGV[0];
        let main = { ".name": "main", ".type": "section", enabled: "1", action: "connection",
            selector_proxy_links: ["hy2://test@hero.example:443/?sni=hero.example#Hysteria2",
                "vless://00000000-0000-0000-0000-000000000001@http.example:443/?type=xhttp&security=tls&sni=http.example&alpn=" + protocol] };
        let tunnel = { ".name": "tunnel", ".type": "section", enabled: "1", action: "connection",
            native_tunnel: ARGV[1], native_tunnel_dns: "0", domain_suffix: "vpn.example" };
        tunnel.native_tunnel_profile = sprintf("%J", ARGV[1] == "warp" ? {type: "masque", profile: "cloudflare"} : {
            type: "wireguard", address: ["10.0.0.2/32"],
            private_key: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            peers: [{address: "127.0.0.1", port: 51820,
                public_key: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=", allowed_ips: ["0.0.0.0/0"]}]
        });
        print(sprintf("%J", {settings:{dns_server:"1.1.1.1", direct_proxy_enabled:"1", enable_yacd:"1"}, section:[main,tunnel]}));
    ' "$1" "$2" >"$WORK/fixture.json"
}

generate() {
    FORKOP_LIB=$1 ucode -L "$1" "$1/xrust/generator.uc" generate-config-fixture \
        "$WORK/fixture.json" "$2" 127.0.0.1 0 1 '' 0.0.53 0 1 0 transport.xhttp.http3
}

case_fixture h2 amneziawg
generate "$FULL" "$WORK/full.json"
generate "$LITE" "$WORK/lite.json"
ucode -e '
    let fs = require("fs"), full = json(fs.readfile(ARGV[0])), lite = json(fs.readfile(ARGV[1]));
    assert(length(filter(full.inbounds, i => i.tag == "direct-proxy-in")) == 1, "full Direct Proxy missing");
    assert(length(filter(lite.inbounds, i => i.tag == "direct-proxy-in")) == 0, "Lite emitted Direct Proxy");
    assert(full.experimental.clash_api.external_ui == "ui", "full YACD missing");
    assert(lite.experimental.clash_api.external_ui == null, "Lite emitted YACD");
    assert(lite.experimental.clash_api.external_controller != "", "Lite lost Clash API");
    assert(length(filter(lite.outbounds, o => o.type == "hysteria2")) == 1, "Lite lost Hysteria2");
    assert(length(filter(lite.outbounds, o => o.type == "hysteria2" && o.routing_mark == 0x08000000)) == 1,
        "Lite should keep the core bypass mark without the Zapret guard bit");
    assert(length(filter(lite.outbounds, o => o.transport?.type == "xhttp" && o.tls?.alpn[0] == "h2")) == 1,
        "Lite lost XHTTP H2");
    assert(length(filter(lite.endpoints, e => e.type == "wireguard")) == 1, "Lite lost AmneziaWG");
    assert(length(filter(lite.route.rules, r => r.protocol == "bittorrent" && r.outbound == "direct-out")) == 1,
        "Lite lost BitTorrent Direct");
' "$WORK/full.json" "$WORK/lite.json"

case_fixture h3 amneziawg
generate "$FULL" "$WORK/full.json"
if generate "$LITE" "$WORK/lite.json" >"$WORK/error" 2>&1; then
    echo 'Lite accepted XHTTP HTTP/3' >&2
    exit 1
fi
grep -F 'requires XHTTP over HTTP/3' "$WORK/error" >/dev/null

case_fixture h2 warp
if generate "$LITE" "$WORK/lite.json" >"$WORK/error" 2>&1; then
    echo 'Lite accepted native WARP' >&2
    exit 1
fi
grep -F 'WARP is unavailable in Forkop X Lite' "$WORK/error" >/dev/null

for component in direct_proxy torrserver_direct zapret_manager; do
    if FORKOP_LIB=$LITE ucode -L "$LITE" "$LITE/components/action.uc" component-action \
        "$component" enable >"$WORK/error"; then
        echo "Lite accepted component action for $component" >&2
        exit 1
    fi
    grep -F 'Component is unavailable in Forkop X Lite' "$WORK/error" >/dev/null
done

release_plan() {
    prefix=$1
    version=$2
    FORKOP_MIRROR_BASE_URL=https://mirror.51343.ru ucode -L "$LITE" "$LITE/components/updater.uc" \
        forkop-release-plan "$version" apk 1 <<EOF
{"tag_name":"$version","assets":[
    {"name":"forkop-lite_$version.apk","browser_download_url":"$prefix/forkop-lite_$version.apk"},
    {"name":"luci-app-forkop-lite_$version.apk","browser_download_url":"$prefix/luci-app-forkop-lite_$version.apk"},
    {"name":"luci-i18n-forkop-lite-ru_$version.apk","browser_download_url":"$prefix/luci-i18n-forkop-lite-ru_$version.apk"}
]}
EOF
}

release_plan https://mirror.51343.ru/forkop/lite/updates/releases/3.1.1 3.1.1 >/dev/null
release_plan /forkop/lite/updates/canary/releases/3.1.1-canary.2 3.1.1-canary.2 >/dev/null
if release_plan https://mirror.51343.ru/forkop/updates/releases/3.1.1 3.1.1 >/dev/null; then
    echo 'Lite accepted a release asset outside the Lite catalog' >&2
    exit 1
fi

echo 'PASS: Forkop Lite configuration and component restrictions'
