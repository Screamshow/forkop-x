#!/bin/sh
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="$ROOT/forkop/files/usr/lib"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export FORKOP_UCI_STATE_FILE="$WORK/settings.uci" FORKOP_DNS_FAILOVER_STATE_FILE="$WORK/no-applied-state.json"
export FORKOP_SECTION_CACHE_DIR="$WORK"

mkdir "$WORK/bin"
cat > "$WORK/bin/curl" <<'SH'
#!/bin/sh
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) body=$2; shift ;;
        --resolve) exit 1 ;;
        https://country.example/) printf '%s\n' "$1" >> "$COUNTRY_CURL_LOG" ;;
    esac
    shift
done
printf '%s\n' '[{"ip":"1.0.0.1","country":"DE"}]' > "$body"
printf '200'
SH
cat > "$WORK/bin/dig" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$COUNTRY_DIG_LOG"
exit 1
SH
chmod +x "$WORK/bin/curl" "$WORK/bin/dig"
export PATH="$WORK/bin:$PATH" FORKOP_COUNTRY_IS_URL=https://country.example/
export COUNTRY_CURL_LOG="$WORK/curl.log" COUNTRY_DIG_LOG="$WORK/dig.log"

cat > "$WORK/test.uc" <<'UC'
    let migration = require("config.migration");
    let dns = require("xrust.dns");
    let bootstrap = require("dns.bootstrap");
    let country = require("xrust.country");
    let fs = require("fs");

    function model(settings) {
        return {
            settings: { ".name": "settings", ".type": "settings", config_version: "1.0.5", ...settings },
            rules: [], sections: [], subscription_url: [], section_interface: [], urltest: []
        };
    }

    function resolver(settings) {
        return dns.bootstrap_config(settings);
    }

    function saved(settings) {
        let lines = [ "forkop.settings=settings" ];
        for (let name in [ "dns_type", "bootstrap_dns_legacy_type", "bootstrap_dns_server", "dns_use_provider", "dns_query_mode" ]) {
            let value = settings[name];
            if (value != null)
                push(lines, "forkop.settings." + name + "=" + join(" ", type(value) == "array" ? value : [ value ]));
        }
        fs.writefile(getenv("FORKOP_UCI_STATE_FILE"), join("\n", lines) + "\n");
        return bootstrap.configured();
    }

    let previous = { dns_server: ["1.1.1.1", "8.8.8.8"], bootstrap_dns_server: "1.1.1.1" };
    assert(dns.state_template(previous).dns_query_mode == "sequential");
    assert(saved(previous).mode == "sequential");
    let parallel = { ...previous, dns_query_mode: "parallel" };
    assert(dns.state_template(parallel).dns_query_mode == "parallel");
    assert(saved(parallel).mode == "parallel");

    for (let protocol in [ "doh", "dot" ]) {
        let old = model({dns_type: protocol, dns_server: "dns.google", bootstrap_dns_server: ["1.1.1.1:53", "192.168.1.53"]});
        let migrated = migration.migrate_forkop_model(old).model;
        let settings = migrated.settings;
        assert(settings.dns_type == protocol && settings.bootstrap_dns_legacy_type == protocol);
        assert(dns.server_config(settings).type == (protocol == "doh" ? "https" : "tls"));
        let applied = dns.state_template(settings);
        assert(applied.dns_type == protocol && applied.bootstrap_dns_type == "udp");
        assert(resolver(settings).type == "udp" && resolver(settings).server_port == 53);
        assert(saved(settings).protocol == "udp" && saved(settings).servers[0] == "1.1.1.1:53");
        let mixed_version = { ...applied, bootstrap_index: 1 };
        delete mixed_version.bootstrap_dns_type;
        assert(dns.normalize_state(settings, mixed_version).bootstrap_index == 1);
        let fresh = { ...settings, bootstrap_dns_server: ["1.1.1.1", "192.168.1.53"] };
        delete fresh.bootstrap_dns_legacy_type;
        assert(dns.normalize_state(fresh, mixed_version).bootstrap_index == 0);
        assert(dns.failover_selection(dns.state_template(fresh), mixed_version) == null);
        assert(resolver(fresh).server_port == (protocol == "doh" ? 443 : 853));
        assert(saved(fresh).protocol == protocol);
        assert(saved({...fresh, dns_use_provider: "1"}).protocol == "udp");
        delete settings.bootstrap_dns_legacy_type;
        let repeated = migration.migrate_forkop_model(migrated).model;
        assert(repeated.settings.bootstrap_dns_legacy_type == null, "migration re-enabled compatibility after explicit selection");
    }

    let fresh = migration.migrate_forkop_model(model({dns_type: "doh", bootstrap_dns_server: "1.1.1.1",
        applied_migrations: [ "bootstrap_dns_protocol_v1" ] })).model.settings;
    assert(fresh.bootstrap_dns_legacy_type == null && resolver(fresh).type == "https");

    let legacy = migration.migrate_podkop_model(model({dns_type: "doh", bootstrap_dns_server: "resolver.lan:5300"}), {}).model.settings;
    let plain = resolver(legacy);
    assert(plain.type == "udp" && plain.server == "resolver.lan" && plain.server_port == 5300);
    assert(length(saved(legacy).servers) == 0, "pre-start fallback must preserve the literal IP requirement");
    let servers = { fixture: "1.0.0.1" };
    assert(country.detect(servers, {}, dns.state_template(legacy)).fixture == "DE",
        "legacy Bootstrap hostname should keep country lookup through the system resolver");
    assert(fs.readfile(getenv("COUNTRY_DIG_LOG")) == null, "legacy hostname used as a direct Bootstrap target");
    assert(country.detect(servers, {}, dns.state_template(fresh)).fixture == null,
        "a configured DoH resolver failure should stop the country lookup");
    let provider = { ...fresh, dns_use_provider: "1", bootstrap_dns_server: "192.0.2.53" };
    assert(saved(provider).provider, "provider cold start should use an explicitly configured fallback");
    assert(country.detect(servers, {}, dns.state_template(provider)).fixture == null,
        "a provider Bootstrap failure should stop the country lookup");
    assert(index(fs.readfile(getenv("COUNTRY_DIG_LOG")), "@192.0.2.53 -p 53") >= 0,
        "provider cold start should try the configured direct UDP fallback");
    provider.bootstrap_dns_server = "resolver.lan";
    assert(length(saved(provider).servers) == 0);
    assert(country.detect(servers, {}, dns.state_template(provider)).fixture == null,
        "a missing provider Bootstrap resolver must not fall through to the system resolver");
    delete legacy.bootstrap_dns_legacy_type;
    assert(resolver(legacy).unsupported != null, "encrypted Bootstrap must reject a hostname dial target");
    print("Bootstrap migrations, effective transport, direct lookups and failover state verified\n");
UC
ucode -L "$LIB" "$WORK/test.uc"
grep -Fq "list applied_migrations 'bootstrap_dns_protocol_v1'" "$ROOT/forkop/files/etc/config/forkop"
grep -Fq "option dns_query_mode 'parallel'" "$ROOT/forkop/files/etc/config/forkop"
[ "$(cat "$COUNTRY_CURL_LOG")" = 'https://country.example/' ]
grep -Fq '+https=/dns-query' "$COUNTRY_DIG_LOG"

for mode in parallel sequential; do
    cat >"$WORK/dns-settings.json" <<JSON
{"settings":{"dns_query_mode":"$mode","dns_server":["1.1.1.1","8.8.8.8"],"bootstrap_dns_server":"1.1.1.1","dns_recovery_check_interval":"invalid"}}
JSON
    if FORKOP_LIB="$LIB" ucode -L "$LIB" "$LIB/config/validator.uc" validate-runtime-fixture \
        "$WORK/dns-settings.json" '{}' >"$WORK/validation.log" 2>&1; then
        [ "$mode" = parallel ] || { echo 'Sequential mode must validate the recovery interval' >&2; exit 1; }
    else
        [ "$mode" = sequential ] || { cat "$WORK/validation.log" >&2; exit 1; }
        grep -Fq 'settings.dns_recovery_check_interval' "$WORK/validation.log"
    fi
done
