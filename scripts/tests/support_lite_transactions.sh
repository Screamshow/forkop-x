#!/bin/sh
# Offline. Pass two manifest/binary pairs to verify a real reinstall as well.
set -eu
umask 077
lib=${FORKOP_SUPPORT_LIB_DIR:-$(cd "$(dirname "$0")/../../forkop/files/usr/lib/support" && pwd)}
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
dir=$root/run
mkdir "$dir"
lite=$root/lite
export FORKOP_SUPPORT_LIB_DIR="$lib" FORKOP_SUPPORT_LITE_DIR="$lite"
. "$lib/lite-install.sh"
state() { :; }
curl() { command cp "$payload" "$dir/lite.download"; }
marker() { printf 'forkop-tailscale-lite\n' > "$1/.forkop-lite"; }
fixture() {
    payload=$root/source
    printf '#!/bin/sh\necho fixture\n' > "$payload"
    export FORKOP_SUPPORT_LITE_METADATA=$root/meta
    printf '{"assets":{"%s":{"url":"https://mirror.51343.ru/forkop/support/tailscale-lite/fixture","size":%s,"sha256":"%s"}}}' \
        "$(uname -m)" "$(wc -c < "$payload")" "$(sha256sum "$payload" | cut -d' ' -f1)" > "$root/meta"
}
fixture
mkdir "$lite.pending"
marker "$lite.pending"
printf incomplete > "$lite.pending/tailscale.combined"
install_lite
lite_installed
test ! -e "$lite.pending"
echo owner > "$lite/.unrelated"
if remove_lite; then exit 1; fi
lite_installed
test "$(cat "$lite/.unrelated")" = owner
rm "$lite/.unrelated"
remove_lite
test ! -e "$lite"
mkdir "$lite.pending"
marker "$lite.pending"
ln -s "$payload" "$lite.pending/tailscale.combined"
if install_lite; then exit 1; fi
test -L "$lite.pending/tailscale.combined"
rm "$lite.pending/tailscale.combined"
cp() { printf short > "$2"; }
if install_lite; then exit 1; fi
unset -f cp
test ! -e "$lite"
test ! -e "$lite.pending"
install_lite
test "$("$lite/tailscale" version)" = fixture
remove_lite
echo 'Partial transfer, foreign files, symlinks, short copy and retry passed'
if [ "$#" != 0 ]; then
    test "$#" = 4
    for pass in initial reinstall; do
        export FORKOP_SUPPORT_LITE_METADATA="$1"
        payload=$2
        shift 2
        install_lite
        lite_installed
        cmp "$payload" "$lite/tailscale.combined"
        expected=$(jsonfilter -i "$FORKOP_SUPPORT_LITE_METADATA" -e '@.version')
        test -n "$expected"
        test "$("$lite/tailscale" version | head -n 1)" = "$expected"
        echo "$pass $expected verified"
        remove_lite
        test ! -e "$lite"
    done
fi
