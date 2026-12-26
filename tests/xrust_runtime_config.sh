#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
FORKOP_LIB=${FORKOP_TEST_LIB:-$root/forkop/files/usr/lib}
export FORKOP_LIB
GENERATOR="$FORKOP_LIB/xrust/generator.uc"
RUNTIME="$FORKOP_LIB/xrust/runtime.uc"
DIAGNOSTICS_UC="$FORKOP_LIB/diagnostics/runtime.uc"
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
export FORKOP_RUNTIME_STATE_DIR="$WORK_DIR/state" TMP_SING_BOX_FOLDER="$WORK_DIR/cache"
fail() { echo "FAIL: $*" >&2; exit 1; }

cat >"$WORK_DIR/xrust" <<'SH'
#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = check ] && [ "$2" = -c ] || exit 64
printf '\nWarning: probe fixture\nError: missing outbound tag\n' >&2
exit 9
SH
chmod 755 "$WORK_DIR/xrust"
if FORKOP_XRUST_BIN="$WORK_DIR/xrust" ucode -L "$FORKOP_LIB" "$RUNTIME" \
    check-config-fixture "$WORK_DIR/config.json" "$WORK_DIR/check.log" >"$WORK_DIR/check-result"; then
    fail 'Xrust check error was ignored'
else
    [ "$?" -eq 9 ] || fail 'Xrust check exit status was lost'
fi
grep -Fxq 'Error: missing outbound tag' "$WORK_DIR/check-result" ||
    fail 'Xrust check error text was lost'
[ "$(ucode -L "$FORKOP_LIB" "$RUNTIME" generator-failure-reason-fixture "$WORK_DIR/check.log" 9)" = 'Error: missing outbound tag' ] ||
    fail 'generator failure must end with the actual error'

check_section="$(printf '%s\n' '[
  {".name":"direct-rule","action":"bypass"},
  {".name":"blocked","action":"block"},
  {".name":"ProxyRule","action":"connection"},
  {".name":"later-proxy","action":"connection"}
]' | ucode -L "$FORKOP_LIB" "$GENERATOR" service-route-check-section-fixture)"
[ "$check_section" = "ProxyRule" ] ||
  fail "public-IP control route must skip route-only actions and select the first connection"

no_proxy_check_section="$(printf '%s\n' '[
  {".name":"direct-rule","action":"bypass"},
  {".name":"blocked","action":"block"}
]' | ucode -L "$FORKOP_LIB" "$GENERATOR" service-route-check-section-fixture)"
[ -z "$no_proxy_check_section" ] ||
  fail "public-IP control route must not treat a route-only action as a remote proxy"

cat >"$WORK_DIR/fakeip-comparison-proxy.json" <<'JSON'
{"route":{"rules":[{"action":"route","outbound":"ProxyRule-out","domain":"ip.podkop.fyi"}]}}
JSON
mkdir -p "$WORK_DIR/fakeip-bin"
cat >"$WORK_DIR/fakeip-bin/dig" <<'EOF_FAKEIP_DIG'
#!/bin/sh
case " $* " in
  *' A '*) [ "${FORKOP_TEST_IPV6_ONLY:-0}" = 1 ] || printf '%s\n' '198.18.0.42' ;;
  *' AAAA '*) printf '%s\n' '2001:2::42' ;;
esac
EOF_FAKEIP_DIG
chmod +x "$WORK_DIR/fakeip-bin/dig"
PATH="$WORK_DIR/fakeip-bin:$PATH" \
  ucode -L "$FORKOP_LIB" "$DIAGNOSTICS_UC" \
    check-fakeip-fixture "$WORK_DIR/fakeip-comparison-proxy.json" \
    >"$WORK_DIR/fakeip-check.json" 2>"$WORK_DIR/fakeip-check.stderr" ||
  fail "FakeIP diagnostics full check failed"
[ ! -s "$WORK_DIR/fakeip-check.stderr" ] ||
  fail "FakeIP diagnostics full check emitted a ucode runtime error"
ucode -e '
  let fs = require("fs");
  let value = json(fs.readfile(ARGV[0]));
  if (!value.fakeip || !value.public_ip_comparison_available ||
      value.IPv4 != "198.18.0.42" || value.IPv6 != "2001:2::42")
    exit(1);
' "$WORK_DIR/fakeip-check.json" ||
  fail "FakeIP diagnostics full check returned an invalid result"

FORKOP_TEST_IPV6_ONLY=1 PATH="$WORK_DIR/fakeip-bin:$PATH" \
  ucode -L "$FORKOP_LIB" "$DIAGNOSTICS_UC" check-fakeip-fixture \
    "$WORK_DIR/fakeip-comparison-proxy.json" >"$WORK_DIR/fakeip-v6-only.json"
ucode -e '
  let fs = require("fs"), value = json(fs.readfile(ARGV[0]));
  if (!value.fakeip || value.IPv4 != "" || value.IP != "2001:2::42")
    die("IPv6-only FakeIP was not recognized\n");
' "$WORK_DIR/fakeip-v6-only.json"

cat >"$WORK_DIR/fakeip-comparison-direct.json" <<'JSON'
{"route":{"rules":[{"action":"route-options","domain":"fakeip.podkop.fyi","override_port":8443}]}}
JSON
if ucode -L "$FORKOP_LIB" "$DIAGNOSTICS_UC" \
  fakeip-public-ip-comparison-available-fixture "$WORK_DIR/fakeip-comparison-direct.json"; then
  fail "FakeIP diagnostics exposed public-IP comparison without a proxy route"
fi

cat >"$WORK_DIR/no-enabled-fixture.json" <<'JSON'
{
  "settings": {
    ".name": "settings",
    ".type": "settings",
    "config_path": "/tmp/xrust/config.json",
    "dns_server": "1.1.1.1",
    "service_listen_address": "127.0.0.1"
  },
  "section": []
}
JSON

if ucode -L "$FORKOP_LIB" "$GENERATOR" generate-config-fixture \
  "$WORK_DIR/no-enabled-fixture.json" "$WORK_DIR/no-enabled.json" "127.0.0.1" "0" \
  >"$WORK_DIR/no-enabled.stdout" 2>"$WORK_DIR/no-enabled.stderr"; then
  fail "generator should reject a config without enabled sections"
fi
if grep -Fq 'unsupported:' "$WORK_DIR/no-enabled.stderr"; then
  fail "generator failure reason must not include redundant unsupported prefix"
fi
grep -Fxq 'no enabled sections' "$WORK_DIR/no-enabled.stderr" ||
  fail "generator failure reason should be concise"

cat >"$WORK_DIR/deferred-section-fixture.json" <<'JSON'
{
  "settings": {
    ".name": "settings",
    ".type": "settings",
    "config_path": "/tmp/xrust/config.json",
    "dns_server": "1.1.1.1",
    "service_listen_address": "127.0.0.1"
  },
  "section": [
    {
      ".name": "subscription_only",
      ".type": "section",
      "enabled": "1",
      "action": "connection",
      "subscription_urls": [ "https://example.com/sub.json" ]
    }
  ]
}
JSON
if ! ucode -L "$FORKOP_LIB" "$GENERATOR" generate-config-fixture \
  "$WORK_DIR/deferred-section-fixture.json" "$WORK_DIR/deferred-section.json" "127.0.0.1" "0" "1" "subscription_only"; then
  fail "generator must skip subscription-only sections deferred until after sing-box starts"
fi
if grep -Fq 'subscription_only-out' "$WORK_DIR/deferred-section.json"; then
  fail "deferred subscription-only section must not be emitted into the initial config"
fi

cat >"$WORK_DIR/domains.json" <<'JSON'
{
  "settings": {
    ".name": "settings",
    ".type": "settings",
    "config_path": "/tmp/xrust/config.json",
    "dns_server": "192.0.2.53",
    "service_listen_address": "127.0.0.1"
  },
  "section": [{
    ".name": "proxy",
    ".type": "section",
    "enabled": "1",
    "action": "connection",
    "outbound_jsons": ["{\"type\":\"direct\"}"],
    "domain": "commented.example # ignored.example\nfull:exact-comment.example // ignored-full.example",
    "domain_suffix": ["сайт.рф", "full:пример.испытание", "keyword:пример", "regex:^сайт[.]рф$"]
  }]
}
JSON
ucode -L "$FORKOP_LIB" "$GENERATOR" generate-config-fixture \
    "$WORK_DIR/domains.json" "$WORK_DIR/domains-runtime.json" 127.0.0.1 0 1 '' 0.0.74
ucode -e '
    let text = require("fs").readfile(ARGV[0]), config = json(text);
    function find(rules, key, value) {
        for (let rule in rules)
            if (index(rule[key] || [], value) >= 0 || find(rule.rules || [], key, value))
                return true;
        return false;
    }
    assert(index(text, "ignored.example") < 0 && index(text, "ignored-full.example") < 0,
        "comments leaked into Xrust configuration");
    for (let matcher in [
        ["domain_suffix", "xn--80aswg.xn--p1ai"],
        ["domain", "xn--e1afmkfd.xn--80akhbyknj4f"],
        ["domain_keyword", "xn--e1afmkfd"],
        ["domain_regex", "^xn--80aswg[.]xn--p1ai$"],
        ["domain_suffix", "commented.example"],
        ["domain", "exact-comment.example"]
    ]) {
        let field = matcher[0], value = matcher[1];
        assert(find(config.dns.rules, field, value), "DNS matcher missing: " + value);
        assert(find(config.route.rules, field, value), "route matcher missing: " + value);
    }
' "$WORK_DIR/domains-runtime.json"

printf '%s\n' 'Xrust runtime configuration and FakeIP diagnostics: OK'
