#!/bin/sh
# Run on OpenWrt. The download command uses ash's 512-byte ulimit units.
set -eu
lib=${FORKOP_TEST_LIB:-/usr/lib/forkop}
action=${FORKOP_TEST_ACTION:-$lib/components/action.uc}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
run() { FORKOP_LIB="$lib" ucode -L "$lib" -- "$action" "$@"; }

[ "$(run temporary-capacity-fixture 100000 12000)" = 12000 ] || fail 'tmpfs hides physical RAM shortage'
[ "$(run temporary-capacity-fixture 6000 12000)" = 6000 ] || fail 'tmpfs quota ignored'
[ "$(run temporary-capacity-fixture 100000 -1)" = -1 ] || fail 'unknown RAM accepted'
if run download-limit-fixture 8192 "$work/download" >/dev/null 2>&1; then fail 'download started without workspace'; fi
[ ! -e "$work/download" ] || fail 'failed download created a file'
if run download-limit-fixture 8193 "$work/download" >/dev/null 2>&1; then fail 'oversized download accepted'; fi
[ "$(wc -c <"$work/download")" -eq 1024 ] || fail 'download exceeded physical RAM budget'
run download-limit-fixture 8196 "$work/fits" >/dev/null
[ "$(wc -c <"$work/fits")" -eq 4096 ] || fail 'download at the size limit was truncated'
echo 'Physical RAM budget and bounded component downloads: OK'
