#!/bin/sh
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CACHE_UC="$ROOT_DIR/forkop/files/usr/lib/subscription/cache.uc"
FORKOP_LIB="$ROOT_DIR/forkop/files/usr/lib"
WORK_DIR="$(mktemp -d)"

cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

mkdir -p "$WORK_DIR/bin"
cat >"$WORK_DIR/bin/dig" <<'SH'
#!/bin/sh
host= server= type= port= source= protocol=udp tls_ca= tls_hostname=
while [ "$#" -gt 0 ]; do
  case "$1" in
    @*) server="${1#@}" ;;
    -p) port="$2"; shift ;;
    -b) source="$2"; shift ;;
    -q) host="$2"; shift ;;
    -t) type="$2"; shift ;;
    +https=*) protocol="$1" ;;
    +tls) protocol="$1" ;;
    +tls-ca=*) tls_ca="$1" ;;
    +tls-hostname=*) tls_hostname="$1" ;;
  esac
  shift
done
printf '%s %s\n' "$host" "$server" >>"${DIG_LOG:?}"
case "$host:$server:$type:$port:$protocol:$tls_hostname" in
  one.example:8.8.8.8:A:53:udp:) ip=203.0.113.11 ;;
  one.example:127.0.0.42:A:12053:udp:)
    [ "$source" = 127.32.0.1 ] || exit 1
    ip=203.0.113.18 ;;
  parallel.example:1.1.1.1:A:53:udp:) sleep 2; ip=203.0.113.21 ;;
  parallel.example:8.8.8.8:A:53:udp:)
    i=0
    while [ "$i" -lt 40 ]; do
      grep -Fxq 'parallel.example 1.1.1.1' "$DIG_LOG" && break
      sleep 0.025
      i=$((i + 1))
    done
    grep -Fxq 'parallel.example 1.1.1.1' "$DIG_LOG" || exit 1
    ip=203.0.113.22 ;;

  parallel-dual.example:1.1.1.1:AAAA:53:udp:) ip=2001:db8::77 ;;
  parallel-dual.example:8.8.8.8:A:53:udp:)
    i=0
    while [ ! -f "$IPV6_ROUTE_PROBED" ] && [ "$i" -lt 40 ]; do
      sleep 0.025
      i=$((i + 1))
    done
    [ -f "$IPV6_ROUTE_PROBED" ] || exit 1
    ip=203.0.113.77 ;;
  parallel-v6.example:1.1.1.1:A:53:udp:) exit 0 ;;
  parallel-v6.example:1.1.1.1:AAAA:53:udp:) ip=2001:db8::66 ;;
  parallel-v6.example:8.8.8.8:*) exec sleep 8 ;;
  two.example:8.8.8.8:A:53:udp:) ip=203.0.113.12 ;;
  shared.example:8.8.8.8:A:53:udp:) ip=203.0.113.13 ;;
  ipv6.example:2001:4860:4860::8888:AAAA:53:udp:) ip=2001:db8::44 ;;
  one.example:192.0.2.54:A:8443:+https=/custom-dns:+tls-hostname=192.0.2.54) ip=203.0.113.14 ;;
  one.example:8.8.8.8:A:853:+tls:+tls-hostname=dns.google) ip=203.0.113.15 ;;
  *) exit 1 ;;
esac
if [ "$protocol" != udp ] && [ "$tls_ca" != '+tls-ca=/etc/ssl/certs/ca-certificates.crt' ]; then
  exit 1
fi
printf '%s\n' "$ip"
SH
cat >"$WORK_DIR/bin/ip" <<'SH'
#!/bin/sh
[ "$#" -eq 4 ] && [ "$1 $2 $3" = '-6 route get' ] || exit 1
if [ "$4" = '2001:db8::77' ]; then
  touch "$IPV6_ROUTE_PROBED"
  exit "${FIXTURE_IPV6_ROUTE_STATUS:-2}"
fi
SH
cat >"$WORK_DIR/bin/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"${CURL_LOG:?}"
out=""
resolve=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--resolve" ]; then resolve="$2"; shift; fi
  if [ "$1" = "-o" ]; then out="$2"; shift; fi
  shift
done
if [ -z "$resolve" ]; then exit 6; fi
if [ -n "${FAIL_FIRST_LIST:-}" ] && [ ! -e "$FAIL_FIRST_LIST" ]; then
  touch "$FAIL_FIRST_LIST"
  printf '503 203.0.113.11'
  exit 22
fi
if [ "${FIXTURE_IPV6_ROUTE_STATUS:-2}" -eq 0 ] && [ "$resolve" = 'parallel-dual.example:443:[2001:db8::77]' ]; then exit 7; fi
if [ "${CURL_RESOLVE_STATUS:-0}" -ne 0 ]; then exit "${CURL_RESOLVE_STATUS}"; fi
printf 'subscription\n' >"$out"
SH
cat >"$WORK_DIR/bin/logger" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >>"${LOGGER_LOG:?}"
SH
cat >"$WORK_DIR/bin/ubus" <<'SH'
#!/bin/sh
[ "$#" -eq 4 ] && [ "$1 $2 $3" = "call service list" ] || exit 1
case "${FIXTURE_UBUS_MODE:-}" in
  unavailable) exit 1 ;;
  malformed) printf '%s\n' 'unavailable'; exit 0 ;;
esac
if [ -f "$FIXTURE_RUNTIME_PID_FILE" ]; then
  printf '%s\n' '{"forkop-xrust":{"instances":{"main":{"running":true,"pid":42}}}}'
else
  printf '%s\n' '{"forkop-xrust":{"instances":{"main":{"running":false,"pid":42}}}}'
fi
SH
chmod 0755 "$WORK_DIR/bin/dig" "$WORK_DIR/bin/ip" "$WORK_DIR/bin/curl" "$WORK_DIR/bin/logger" "$WORK_DIR/bin/ubus"
ln -s ip "$WORK_DIR/bin/ip-full"

export PATH="$WORK_DIR/bin:$PATH"
export DIG_LOG="$WORK_DIR/dig.log"
export CURL_LOG="$WORK_DIR/curl.log"
export LOGGER_LOG="$WORK_DIR/logger.log"
export IPV6_ROUTE_PROBED="$WORK_DIR/ipv6-route-probed"
UCI_STATE="$WORK_DIR/uci.state"
export FORKOP_LIB FORKOP_SECTION_CACHE_DIR="$WORK_DIR"
export FORKOP_DNS_FAILOVER_STATE_FILE="$WORK_DIR/no-failover-state.json"
export FIXTURE_RUNTIME_PID_FILE="$WORK_DIR/xrust.pid"

download() {
  printf 'forkop.settings=settings\nforkop.settings.bootstrap_dns_server=%s\nforkop.settings.dns_type=%s\nforkop.settings.dns_use_provider=%s\nforkop.settings.dns_query_mode=%s\n' \
    "$1" "${4:-udp}" "${5:-0}" "${6:-sequential}" >"$UCI_STATE"
  CURL_RESOLVE_STATUS="${2:-0}" \
    FORKOP_UCI_STATE_FILE="$UCI_STATE" \
    ucode -L "$FORKOP_LIB" "$CACHE_UC" download-subscription-fixture "$3" "$WORK_DIR/result" "" "" "" ""
}

# One URL, ordered Bootstrap DNS fallback, and no URL secret in Forkop logs.
: >"$DIG_LOG"; : >"$CURL_LOG"; : >"$LOGGER_LOG"
download '1.1.1.1 8.8.8.8' 0 'https://one.example/sub?token=secret' || fail 'bootstrap download failed'
[ "$(head -n 1 "$DIG_LOG")" = 'one.example 1.1.1.1' ] || fail 'first Bootstrap DNS was not tried first'
grep -Fxq 'one.example 8.8.8.8' "$DIG_LOG" || fail 'second Bootstrap DNS was not tried'
grep -Fq -- '--resolve one.example:443:203.0.113.11' "$CURL_LOG" || fail 'curl did not retain hostname through --resolve'
grep -Eq -- '--max-time ([1-9]|1[0-9]|20) --max-filesize 16777216' "$CURL_LOG" || fail 'runtime fetch size or time bound is missing'
grep -Fq -- '-k' "$CURL_LOG" && fail 'bootstrap download must not disable TLS verification'
grep -Fq 'secret' "$LOGGER_LOG" && fail 'subscription token leaked to logger'

# The fast resolver must win even when the first resolver is already querying.
: >"$DIG_LOG"; : >"$CURL_LOG"
download '1.1.1.1 8.8.8.8' 0 'https://parallel.example/sub' udp 0 parallel || fail 'parallel bootstrap download failed'
grep -Fq -- '--resolve parallel.example:443:203.0.113.22' "$CURL_LOG" || fail 'parallel bootstrap did not use the fast answer'

# A fast AAAA without a route must leave the IPv4 query eligible.
: >"$CURL_LOG"
download '1.1.1.1 8.8.8.8' 0 'https://parallel-dual.example/sub' udp 0 parallel || fail 'parallel bootstrap rejected the routable IPv4 answer'
grep -Fq -- '--resolve parallel-dual.example:443:203.0.113.77' "$CURL_LOG" || fail 'parallel bootstrap selected an unroutable address'

# The route may exist even if IPv6 connection attempts fail. Give curl both
# addresses so it can connect over IPv4 within the same download budget.
: >"$CURL_LOG"; rm -f "$IPV6_ROUTE_PROBED"
FIXTURE_IPV6_ROUTE_STATUS=0 download '1.1.1.1 8.8.8.8' 0 'https://parallel-dual.example/sub' udp 0 parallel || fail 'parallel bootstrap lost IPv4 fallback'
grep -Fq -- '--resolve parallel-dual.example:443:[2001:db8::77],203.0.113.77' "$CURL_LOG" || fail 'curl did not receive an IPv4 fallback for the fast AAAA answer'

: >"$CURL_LOG"; rm -f "$IPV6_ROUTE_PROBED"
FIXTURE_IPV6_ROUTE_STATUS=0 FORKOP_UCI_STATE_FILE="$UCI_STATE" FORKOP_RUNTIME_STATE_DIR="$WORK_DIR/runtime" \
  ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/updates.uc" download-list-file \
    'https://parallel-dual.example/list' "$WORK_DIR/list" "" || fail 'list download lost IPv4 fallback'
grep -Fq -- '--resolve parallel-dual.example:443:[2001:db8::77],203.0.113.77' "$CURL_LOG" || fail 'list download did not pass both addresses'

# An active guard must pin the first direct transfer even if system DNS
# would return a successful FakeIP answer. Simulate a 503, then recovery.
: >"$CURL_LOG"; : >"$LOGGER_LOG"
mkdir -p "$WORK_DIR/guard"
printf '{}' >"$WORK_DIR/guard/guard.json"
printf 'forkop.settings=settings\nforkop.settings.bootstrap_dns_server=8.8.8.8\n' >"$UCI_STATE"
FAIL_FIRST_LIST="$WORK_DIR/first" FORKOP_UCI_STATE_FILE="$UCI_STATE" FORKOP_RULESET_RUNTIME_CACHE_DIR="$WORK_DIR/guard" \
  ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/updates.uc" download-list-file \
    'https://one.example/discord.lst?token=secret' "$WORK_DIR/list" "" || fail 'guarded retry failed'
head -n 1 "$CURL_LOG" | grep -Fq -- '--resolve one.example:443:203.0.113.11' || fail 'guard skipped bootstrap'
grep -Fq 'curl=22 http=503 bootstrap=203.0.113.11 peer=203.0.113.11' "$LOGGER_LOG" || fail 'missing transfer details'
if grep -Fq secret "$LOGGER_LOG"; then fail 'list query leaked'; fi

# Bootstrap resolution accepts IPv6 DNS targets and answers. --resolve must
# bracket the IPv6 answer and retain the subscription's custom HTTPS port.
: >"$DIG_LOG"; : >"$CURL_LOG"
download '2001:4860:4860::8888' 0 'https://ipv6.example:8443/sub' || fail 'IPv6 bootstrap download failed'
grep -Fxq 'ipv6.example 2001:4860:4860::8888' "$DIG_LOG" || fail 'IPv6 Bootstrap DNS was not tried'
grep -Fq -- '--resolve ipv6.example:8443:[2001:db8::44]' "$CURL_LOG" || fail 'curl IPv6 --resolve or custom HTTPS port is incorrect'

# A dead A resolver must not consume the budget before AAAA is attempted.
: >"$DIG_LOG"; : >"$CURL_LOG"
download '1.1.1.1 8.8.8.8' 0 'https://parallel-v6.example:8443/sub' udp 0 parallel || fail 'parallel IPv6 bootstrap failed with one dead resolver'
grep -Fq -- '--resolve parallel-v6.example:8443:[2001:db8::66]' "$CURL_LOG" || fail 'parallel bootstrap discarded the AAAA answer'

# Three sources are handled by the same downloader; same-host calls stay generic.
for url in 'https://one.example/a' 'https://two.example/b' 'https://shared.example/c' 'https://shared.example/d'; do
  download '8.8.8.8' 0 "$url" || fail "bootstrap download failed for $url"
done
grep -Fc 'shared.example 8.8.8.8' "$DIG_LOG" | grep -qx '2' || fail 'shared hostname was not handled per subscription request'

# No Bootstrap DNS preserves the existing system-resolver attempt and does not mutate DNS state.
: >"$DIG_LOG"; : >"$CURL_LOG"
if download '' 0 'https://one.example/no-bootstrap'; then fail 'broken system resolver unexpectedly succeeded'; fi
[ ! -s "$DIG_LOG" ] || fail 'empty Bootstrap DNS list must not run direct lookup'
grep -Fq -- '--resolve' "$CURL_LOG" && fail 'empty Bootstrap DNS list must not use --resolve'

# Exhausted Bootstrap DNS preserves the existing failed-system-DNS result and
# does not mutate the configured Bootstrap DNS list.
: >"$DIG_LOG"; : >"$CURL_LOG"
if download '1.1.1.1' 0 'https://one.example/bootstrap-unavailable'; then fail 'unavailable Bootstrap DNS unexpectedly succeeded'; fi
grep -Fxq 'one.example 1.1.1.1' "$DIG_LOG" || fail 'configured Bootstrap DNS was not attempted'
grep -Fxq 'forkop.settings.bootstrap_dns_server=1.1.1.1' "$UCI_STATE" || fail 'Bootstrap DNS configuration was changed'
grep -Fq -- '--resolve' "$CURL_LOG" && fail 'failed Bootstrap DNS must not use --resolve'

# IP literals do not require lookup or --resolve.
: >"$DIG_LOG"; : >"$CURL_LOG"
if download '8.8.8.8' 0 'https://203.0.113.42/sub'; then fail 'IP literal must keep the normal resolver/download path'; fi
[ ! -s "$DIG_LOG" ] || fail 'IP literal triggered Bootstrap DNS lookup'

# A TLS/certificate error after resolution remains an error and never falls back to -k.
: >"$CURL_LOG"
if download '8.8.8.8' 60 'https://one.example/invalid-cert'; then fail 'invalid TLS certificate was accepted'; fi
grep -Fq -- '-k' "$CURL_LOG" && fail 'TLS failure path used -k'

# Bootstrap inherits DoH and DoT, including endpoint overrides and strict identity.
: >"$CURL_LOG"
download '192.0.2.54:8443/custom-dns' 0 'https://one.example/doh' doh || fail 'DoH Bootstrap DNS failed'
grep -Fq -- '--resolve one.example:443:203.0.113.14' "$CURL_LOG" || fail 'DoH answer was not used'
grep -Fq -- '/custom-dns' "$LOGGER_LOG" && fail 'DoH endpoint path leaked to logger'
download '8.8.8.8' 0 'https://one.example/dot' dot || fail 'DoT Bootstrap DNS failed'
grep -Fq -- '--resolve one.example:443:203.0.113.15' "$CURL_LOG" || fail 'DoT answer was not used'
if download '8.8.8.8' 0 'https://one.example/doh-failure' doh; then
  fail 'failed DoH Bootstrap DNS fell back to UDP'
fi

# Cold startup needs a direct UDP fallback before the provider runtime exists.
: >"$DIG_LOG"; : >"$CURL_LOG"
download '8.8.8.8' 0 'https://one.example/provider-cold-start' doh 1 || fail 'provider cold-start UDP Bootstrap DNS failed'
grep -Fq -- '--resolve one.example:443:203.0.113.11' "$CURL_LOG" || fail 'cold-start fallback did not use direct UDP'
cat >"$WORK_DIR/.dns-failover.json" <<'JSON'
{"version":1,"provider":true,"dns_query_mode":"parallel","health_probe_mode":"loopback-source-v1","bootstrap_servers":["192.0.2.53","2001:db8::53"],"bootstrap_index":0}
JSON
export FORKOP_DNS_HEALTH_PORT_BASE=10053
: >"$DIG_LOG"; : >"$CURL_LOG"
download '8.8.8.8' 0 'https://one.example/provider-stopped' doh 1 || fail 'stale provider snapshot blocked cold-start fallback'
grep -Fq -- '--resolve one.example:443:203.0.113.11' "$CURL_LOG" || fail 'stale provider snapshot did not use direct UDP'
grep -Fq '127.0.0.42' "$DIG_LOG" && fail 'stale provider snapshot tried the local listener while stopped'

printf '42\n' >"$FIXTURE_RUNTIME_PID_FILE"
: >"$DIG_LOG"; : >"$CURL_LOG"
download '8.8.8.8' 0 'https://one.example/provider' doh 1 || fail 'provider loopback Bootstrap DNS failed'
grep -Fq -- '--resolve one.example:443:203.0.113.18' "$CURL_LOG" || fail 'provider fallback did not use loopback'
grep -Fq '8.8.8.8' "$DIG_LOG" && fail 'provider fallback fell through to manual DNS'

for mode in unavailable malformed; do
  : >"$DIG_LOG"; : >"$CURL_LOG"
  FIXTURE_UBUS_MODE="$mode" download '8.8.8.8' 0 'https://one.example/provider-unknown' doh 1 ||
    fail "applied provider route was lost when ubus was $mode"
  grep -Fq -- '--resolve one.example:443:203.0.113.18' "$CURL_LOG" ||
    fail "applied provider probe did not survive $mode ubus"
  grep -Fq '8.8.8.8' "$DIG_LOG" && fail "manual DNS was used when ubus was $mode"
done

: >"$DIG_LOG"; : >"$CURL_LOG"
download '8.8.8.8' 0 'https://one.example/unapplied-manual' doh 0 || fail 'applied provider DNS lost to a UCI draft'
grep -Fq -- '--resolve one.example:443:203.0.113.18' "$CURL_LOG" || fail 'draft manual DNS replaced the applied provider route'
grep -Fq '8.8.8.8' "$DIG_LOG" && fail 'applied provider DNS leaked a query to manual DNS'

: >"$DIG_LOG"; : >"$CURL_LOG"
cat >"$WORK_DIR/.dns-failover.json" <<'JSON'
{"version":1,"provider":false,"dns_query_mode":"sequential","bootstrap_dns_type":"dot","bootstrap_servers":["8.8.8.8"],"bootstrap_index":0}
JSON
download '1.1.1.1' 0 'https://one.example/unapplied-provider' udp 1 || fail 'applied manual DNS lost to a UCI draft'
grep -Fq -- '--resolve one.example:443:203.0.113.15' "$CURL_LOG" || fail 'draft provider DNS replaced the applied manual route'
grep -Fxq 'one.example 8.8.8.8' "$DIG_LOG" || fail 'the active DoT server was not used'
grep -Fq '1.1.1.1' "$DIG_LOG" && fail 'applied manual DNS leaked a query to the draft server'

printf 'subscription bootstrap DNS checks passed\n'
