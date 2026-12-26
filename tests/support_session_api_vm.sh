#!/bin/sh
set -eu
LIB=${LIB:-/usr/lib/forkop/support}
TEST_ROOT=$(mktemp -d /tmp/forkop-support-api.XXXXXX)
trap 'rm -rf "$TEST_ROOT"' EXIT
export LIB TEST_ROOT FORKOP_SUPPORT_LIB_DIR="$LIB"
mkdir "$TEST_ROOT/session" "$TEST_ROOT/lite" "$TEST_ROOT/bin"
ln -s /bin/sh "$TEST_ROOT/bin/dropbear"
printf 'forkop-tailscale-lite\n' > "$TEST_ROOT/lite/.forkop-lite"
printf '#!/bin/sh\necho fixture\n' > "$TEST_ROOT/lite/tailscale.combined"
chmod 755 "$TEST_ROOT/lite/tailscale.combined"
ln -s tailscale.combined "$TEST_ROOT/lite/tailscale"
ln -s tailscale.combined "$TEST_ROOT/lite/tailscaled"
cat > "$TEST_ROOT/bin/ubus" <<'EOF'
#!/bin/sh
[ ! -e "$TEST_ROOT/unknown" ] || exit 1
if [ -e "$TEST_ROOT/stopping" ]; then
    rm "$TEST_ROOT/stopping"
    printf '{"forkop-support":{"instances":{"test":{"running":true}}}}'
    exit 0
fi
if [ -e "$TEST_ROOT/active" ]; then printf '{"forkop-support":{"instances":{"test":{"running":true}}}}'; else printf '{}'; fi
EOF
cat > "$TEST_ROOT/service" <<'EOF'
#!/bin/sh
case "$1" in start) touch "$TEST_ROOT/active";; stop) rm -f "$TEST_ROOT/active"; touch "$TEST_ROOT/stopping";; enable) :;; *) exit 1;; esac
EOF
chmod 755 "$TEST_ROOT/bin/ubus" "$TEST_ROOT/service"
PATH="$TEST_ROOT/bin:$PATH" ucode "${API_TEST:-$(dirname "$0")/support_session_api.uc}"
