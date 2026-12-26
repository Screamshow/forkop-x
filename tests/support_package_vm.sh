#!/bin/sh
# No real package mutations. Requires the main Tailscale service disabled/stopped.
set -eu
test_dir=$(mktemp -d /tmp/forkop-support-package-test.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
mkdir "$test_dir/bin" "$test_dir/session"
for tool in cat cut tr mv rm rmdir sleep mkdir ucode; do
    ln -s "$(command -v "$tool")" "$test_dir/bin/$tool"
done
worker=${WORKER:-/usr/lib/forkop/support/worker.sh}
export FORKOP_SUPPORT_DIR="$test_dir/session"
export FORKOP_SUPPORT_LITE_DIR="$test_dir/lite"
export FORKOP_SUPPORT_AUTHORIZED_KEYS="$test_dir/authorized_keys"
export FORKOP_SUPPORT_PACKAGE_LOG="$test_dir/package.log"
export PATH="$test_dir/bin"
handoff() {
    mkdir "$FORKOP_SUPPORT_DIR/lock"
    printf '%s' "$1" > "$FORKOP_SUPPORT_DIR/operation"
    printf '{"schema":2,"operation":"%s","phase":"removing","session_id":"%s","deadline":%s}' "$1" "$(cat /proc/sys/kernel/random/uuid)" "$(( $(cut -d. -f1 /proc/uptime) + 60 ))" > "$FORKOP_SUPPORT_DIR/status.json"
}
for manager in apk opkg; do
    /bin/rm -f "$test_dir/bin/apk" "$test_dir/bin/opkg"
    /bin/cat > "$test_dir/bin/$manager" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "$FORKOP_SUPPORT_PACKAGE_LOG"
exit "${FORKOP_SUPPORT_PACKAGE_EXIT:-0}"
EOF
    /bin/chmod 755 "$test_dir/bin/$manager"
    rm -f "$FORKOP_SUPPORT_PACKAGE_LOG"
    for action in remove remove-lite; do
        handoff "$action"
        if /bin/sh "$worker"; then exit 1; fi
        test ! -f "$FORKOP_SUPPORT_PACKAGE_LOG"
    done
    lite=$FORKOP_SUPPORT_LITE_DIR
    mkdir "$lite"
    printf 'forkop-tailscale-lite\n' > "$lite/.forkop-lite"
    printf 'fixture\n' > "$lite/tailscale.combined"
    /bin/ln -s tailscale.combined "$lite/tailscale"
    /bin/ln -s tailscale.combined "$lite/tailscaled"
    for action in remove-lite remove-package; do
        handoff "$action"
        if /bin/sh "$worker"; then exit 1; fi
        test ! -f "$FORKOP_SUPPORT_PACKAGE_LOG"
        test -f "$lite/.forkop-lite"
    done
    /bin/chmod 755 "$lite/tailscale.combined"
    handoff remove-lite
    /bin/sh "$worker"
    test ! -e "$lite"
    test ! -f "$FORKOP_SUPPORT_PACKAGE_LOG"
    for result in 0 1; do
        export FORKOP_SUPPORT_PACKAGE_EXIT=$result
        handoff remove-package
        if /bin/sh "$worker"; then actual=0; else actual=1; fi
        [ "$actual" = "$result" ]
        expected='remove tailscale'
        [ "$manager" != apk ] || expected='del tailscale'
        [ "$(cat "$FORKOP_SUPPORT_PACKAGE_LOG")" = "$expected" ]
        test ! -d "$FORKOP_SUPPORT_DIR/lock"
        test ! -e "$FORKOP_SUPPORT_DIR/operation"
    done
done
echo 'APK and OPKG removal success/failure cleanup passed (mock managers)'
