#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
lib=${FORKOP_TEST_LIB:-$root/forkop/files/usr/lib}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export FORKOP_LIB="$lib" FORKOP_CONFIG_NAME=forkop-ui-probe-test
export FORKOP_XRUST_BIN="$work/xrust" FORKOP_UI_STATE_DIR="$work/state"
export FORKOP_UI_SING_BOX_VERSION_CACHE_FILE="$work/xrust-version"
export FORKOP_UI_SING_BOX_VERSION_CACHE_LOCK_DIR="$work/xrust-version.lock"
export FORKOP_UI_SING_BOX_VERSION_PROBE_TIMEOUT_SECONDS=1
export FORKOP_UI_SING_BOX_VERSION_PROBE_FAILURE_TTL_SECONDS=30
export PROBE_WORK="$work"

fail() { echo "FAIL: $*" >&2; exit 1; }
capabilities() { ucode -L "$lib" "$lib/service/ui.uc" get-ui-capabilities; }
probe_count_is() { [ "$(wc -l <"$work/probes")" -eq "$1" ] || fail "$2"; }
check_flags() {
    ucode -e '
        let value = json(require("fs").readfile(ARGV[0]));
        assert(value.forkop_lite === 0, "Full edition");
        assert(value.xrust_tailscale === int(ARGV[1]), "Tailscale");
        assert(value.xrust_bittorrent_direct === int(ARGV[2]), "BitTorrent");
        assert(value.xrust_socks5 === int(ARGV[3]), "SOCKS5");
    ' "$@"
}
write_probe() {
    cat >"$work/xrust.new" <<'SH'
#!/bin/sh
[ "$#" -eq 1 ] && [ "$1" = version ] || exit 1
printf 'probe\n' >>"$PROBE_WORK/probes"
if [ "${PROBE_MODE:-fast}" = slow ]; then
    printf '%s\n' "$$" >"$PROBE_WORK/slow-pid"
    exec sleep 15
fi
printf 'xrust version 0.0.74\n'
SH
    printf '%s\n' "$@" >>"$work/xrust.new"
    chmod 755 "$work/xrust.new"
    mv -f "$work/xrust.new" "$FORKOP_XRUST_BIN"
}

write_probe "printf 'Tags: with_quic,with_tailscale\n'" \
    "printf 'Features: outbound.socks5,sniff.bittorrent-extended\n'"
capabilities >"$work/fast-one.json"
capabilities >"$work/fast-two.json"
probe_count_is 1 'successful probe was not cached'
check_flags "$work/fast-one.json" 1 1 1
cmp "$work/fast-one.json" "$work/fast-two.json"

# Changing the binary signature must invalidate cached feature flags.
write_probe "printf 'Tags: with_quic\n'" "printf 'Features: outbound.socks5\n'"
capabilities >"$work/changed.json"
probe_count_is 2 'replaced binary did not invalidate cache'
check_flags "$work/changed.json" 0 0 1

rm "$FORKOP_UI_SING_BOX_VERSION_CACHE_FILE"
: >"$work/probes"
workers=""
started=$(cut -d. -f1 /proc/uptime)
for i in 1 2 3 4 5 6 7 8; do
    PROBE_MODE=slow capabilities >"$work/slow-$i.json" &
    workers="$workers $!"
done
for pid in $workers; do wait "$pid"; done
elapsed=$(( $(cut -d. -f1 /proc/uptime) - started ))
[ "$elapsed" -le 5 ] || fail "probe timeout took ${elapsed}s"
probe_count_is 1 'parallel UI requests did not share one probe'
for output in "$work"/slow-*.json; do check_flags "$output" 0 0 0; done
if kill -0 "$(cat "$work/slow-pid")" 2>/dev/null; then fail 'timed-out probe still running'; fi
[ ! -e "$FORKOP_UI_SING_BOX_VERSION_CACHE_LOCK_DIR" ] || fail 'probe lock leaked'
capabilities >"$work/cached-failure.json"
check_flags "$work/cached-failure.json" 0 0 0
probe_count_is 1 'failed result ignored its cache TTL'

rm "$FORKOP_UI_SING_BOX_VERSION_CACHE_FILE"
mkdir "$FORKOP_UI_SING_BOX_VERSION_CACHE_LOCK_DIR"
printf '2147483647\n' >"$FORKOP_UI_SING_BOX_VERSION_CACHE_LOCK_DIR/pid"
capabilities >"$work/recovered.json"
check_flags "$work/recovered.json" 0 0 1
probe_count_is 2 'stale lock prevented a subsequent probe'
[ ! -e "$FORKOP_UI_SING_BOX_VERSION_CACHE_LOCK_DIR" ] || fail 'stale probe lock leaked'
echo 'LuCI Xrust probe cache, timeout, concurrency and lock recovery: OK'
