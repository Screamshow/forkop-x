#!/bin/sh
# On OpenWrt 24/25, stage a local Full LuCI archive without installing it.
# FORKOP_TEST_VM=1 sh repository_package_stage_vm.sh ARCHIVE PACKAGE_VERSION
# PACKAGE_VERSION uses the native format (e.g. 3.2.9-canary.5 or 3.2.9_rc5).
set -eu
umask 077
[ "${FORKOP_TEST_VM:-}" = 1 ] || { echo 'Set FORKOP_TEST_VM=1 on a test VM' >&2; exit 1; }
ubus call system board | grep -qi VMware || { echo 'VMware VM required' >&2; exit 1; }
archive_arg=${1:?stage a current Full LuCI package archive}
version=${2:?expected native package version required}
FORKOP_TEST_ARCHIVE=$(cd "$(dirname "$archive_arg")" && pwd)/$(basename "$archive_arg")
test -s "$FORKOP_TEST_ARCHIVE"
lib=${FORKOP_TEST_LIB:-/usr/lib/forkop}
if command -v apk >/dev/null 2>&1; then manager=apk; else manager=opkg; fi
FORKOP_TEST_REAL_MANAGER=$(command -v "$manager")
work=$(mktemp -d /tmp/forkop-repository-stage-test.XXXXXX)
FORKOP_TEST_PACKAGE_EVENTS="$work/packages.events"
export FORKOP_TEST_ARCHIVE FORKOP_TEST_REAL_MANAGER FORKOP_TEST_PACKAGE_EVENTS
mkdir "$work/bin"
cat > "$work/bin/$manager" <<'WRAP'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$FORKOP_TEST_PACKAGE_EVENTS"
case "$1" in
    update) exit 0 ;;
    fetch)
        # Deliver the local fixture where apk fetch normally writes it.
        [ "$2" = -o ] && [ "$4" = luci-app-forkop ]
        cp "$FORKOP_TEST_ARCHIVE" "$3/luci-app-forkop-fixture.apk"
        ;;
    download)
        [ "$2" = luci-app-forkop ]
        cp "$FORKOP_TEST_ARCHIVE" "$PWD/luci-app-forkop-fixture.ipk"
        ;;
    --allow-untrusted|print-architecture|--print-arch)
        exec "$FORKOP_TEST_REAL_MANAGER" "$@"
        ;;
    *) echo "Unexpected package manager call: $*" >&2; exit 99 ;;
esac
WRAP
chmod 700 "$work/bin/$manager"
package_list() {
    if [ "$manager" = apk ]; then
        apk list --installed --manifest > "$work/unsorted-packages"
    else
        opkg list-installed > "$work/unsorted-packages"
    fi
    sort "$work/unsorted-packages"
}
cleanup() {
    if [ -f "$work/success.json" ]; then
        path=$(jsonfilter -i "$work/success.json" -e '@.path' 2>/dev/null || true)
        directory=$(dirname "$path")
        case "$directory" in
            /tmp/forkop-updates.*)
                rm -f "$path" "$directory/.forkop-owner"
                rmdir "$directory" 2>/dev/null || true
                ;;
        esac
    fi
}
trap cleanup EXIT
package_list > "$work/packages.before"
sha256sum /etc/config/forkop > "$work/config.before.sha256"
run_stage() {
    PATH="$work/bin:$PATH" FORKOP_LIB="$lib" ucode -L "$lib" \
        "$lib/components/action.uc" repository-package-stage-fixture luci-app-forkop "$1"
}
fail() { echo "FAIL: $*; evidence: $work" >&2; exit 1; }
run_stage "$version" > "$work/success.json" 2> "$work/success.err" || fail 'exact package could not be staged'
[ "$(jsonfilter -i "$work/success.json" -e '@.name')" = luci-app-forkop ] || fail 'wrong package identity'
[ "$(jsonfilter -i "$work/success.json" -e '@.version')" = "$version" ] || fail 'wrong package version'
path=$(jsonfilter -i "$work/success.json" -e '@.path')
cmp "$FORKOP_TEST_ARCHIVE" "$path" || fail 'staged archive differs'
if run_stage 0.0.0 > "$work/wrong-version.json" 2> "$work/wrong-version.err"; then
    fail 'archive with a different version was accepted'
fi
if grep -Eq 'Type error|Syntax error|Near here' "$work/success.err" "$work/wrong-version.err"; then
    fail 'staging crashed'
fi
[ "$(grep -Ec '^(fetch -o .+|download) luci-app-forkop$' "$FORKOP_TEST_PACKAGE_EVENTS")" -eq 2 ]
package_list > "$work/packages.after"
cmp "$work/packages.before" "$work/packages.after" || fail 'installed packages changed'
sha256sum -c "$work/config.before.sha256" || fail 'configuration changed'
echo "PASS: exact archive staged and different version rejected ($manager); evidence: $work"
