#!/bin/sh
# Linux host only. Exercise the actual shell lifecycle, with a private Unix
# socket, fake CLI and key file. No network, root, package or SSH operations.
set -eu
root=$(CDPATH='' cd -- "$(dirname "$0")/../.." && pwd)
worker_path=$root/forkop/files/usr/lib/support/worker.sh
tmp=$(mktemp -d)
worker=
sleep 120 & primary=$!
finish() {
    if [ -n "$worker" ]; then
        kill -KILL "$worker" 2>/dev/null || true
        wait "$worker" 2>/dev/null || true
    fi
    kill "$primary" 2>/dev/null || true
    wait "$primary" 2>/dev/null || true
    rm -rf "$tmp"
}
trap finish EXIT
mkdir "$tmp/bin" "$tmp/run"
export FORKOP_SUPPORT_DIR="$tmp/run" FORKOP_SUPPORT_LITE_DIR="$tmp/lite"
export FORKOP_SUPPORT_LIB_DIR="$tmp/bin" FORKOP_SUPPORT_OPERATOR_IP=
export PATH="$tmp/bin:$PATH"
printf 'lite_installed() { return 1; }\n' > "$tmp/bin/lite-install.sh"
cat > "$tmp/bin/ucode" <<'EOF'
#!/bin/sh
case "$1" in
    -e) echo "start $sid $expiry";;
    */health.uc) echo 100.64.0.2;;
    */ssh-access.uc)
        case "$2" in
            add) touch "$FORKOP_SUPPORT_DIR/test-key";;
            remove) rm -f "$FORKOP_SUPPORT_DIR/test-key";;
        esac;;
    *) exit 1;;
esac
EOF
cat > "$tmp/bin/tailscaled" <<'EOF'
#!/usr/bin/env python3
import os, socket, time
with socket.socket(socket.AF_UNIX) as sock:
    sock.bind(os.environ["FORKOP_SUPPORT_DIR"] + "/socket")
    time.sleep(60)
EOF
cat > "$tmp/bin/tailscale" <<'EOF'
#!/bin/sh
if [ "$failure" = auth ]; then
    echo "$$" > "$FORKOP_SUPPORT_DIR/auth-pid"
    exec sleep 45
fi
exit 0
EOF
chmod +x "$tmp/bin/tailscaled" "$tmp/bin/tailscale" "$tmp/bin/ucode"
cd "$FORKOP_SUPPORT_DIR"
for failure in worker guard early freeze cancel auth; do
    export failure
    mkdir lock
    rm -f cancelled status.json
    printf start > operation
    printf fixture > auth.key
    ttl=30
    [ "$failure" != freeze ] || ttl=8
    sid=$(cat /proc/sys/kernel/random/uuid)
    expiry=$(( $(cut -d. -f1 /proc/uptime) + ttl ))
    export sid expiry
    sh "$worker_path" & worker=$!
    if [ "$failure" = early ]; then
        count=0
        while [ ! -s "lock/$sid" ]; do
            count=$((count+1)); test "$count" -lt 200
            sleep .01
        done
    else
        for i in 1 2 3 4 5 6 7; do
            if [ "$failure" = auth ] && [ -s auth-pid ] && [ -s cli-owner ]; then break; fi
            grep -q '"phase":"connected"' status.json 2>/dev/null && break
            sleep 1
        done
        if [ "$failure" = auth ]; then
            test -f auth.key
            client=$(cat auth-pid)
            kill -0 "$client"
        else
            grep -q '"phase":"connected"' status.json
            test -f test-key
        fi
        test -S socket
    fi
    read -r daemon start < "lock/$sid"
    guard=$(awk '/^PPid:/ { print $2 }' "/proc/$daemon/status")
    test "$guard" -gt 1
    test "$(awk '/^PPid:/ { print $2 }' "/proc/$guard/status")" = "$worker"
    case "$failure" in
        worker)
            # A reused PID is insufficient to identify a session process.
            printf '%s %s 0\n' "$sid" "$primary" > cli-owner
            kill -KILL "$worker";;
        auth) kill -KILL "$worker";;
        guard|early) kill -KILL "$guard";;
        freeze) kill -STOP "$worker";;
        cancel) touch cancelled;;
    esac
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [ -d lock ] || break
        sleep 1
    done
    test ! -d lock
    wait "$worker" 2>/dev/null || true
    worker=
    test ! -e "/proc/$daemon/exe"
    test ! -e test-key
    test ! -e socket
    test ! -e auth.key
    test ! -e cli-owner
    if [ "$failure" = auth ]; then test ! -e "/proc/$client/exe"; fi
    test ! -e operation
    kill -0 "$primary"
    echo "support guard passed: $failure"
done
