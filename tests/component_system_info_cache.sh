#!/bin/sh
set -eu

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin"

export FORKOP_LIB="${FORKOP_TEST_LIB:-$ROOT_DIR/forkop/files/usr/lib}"
export FORKOP_RUNTIME_STATE_DIR="$WORK_DIR/runtime"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK_DIR/persistent"
export TMP_SUBSCRIPTION_FOLDER="$WORK_DIR/subscriptions"
export FORKOP_UCI_STATE_FILE="$WORK_DIR/uci"
export FORKOP_SERVICE_INIT="$WORK_DIR/bin/forkop-init"
export PATH="$WORK_DIR/bin:$PATH"
unset FORKOP_SYSTEM_INFO_CACHE_FILE

cat > "$FORKOP_SERVICE_INIT" <<'INIT'
#!/bin/sh
[ "$1" = reload ]
INIT
chmod +x "$FORKOP_SERVICE_INIT"

check_direct_proxy_status() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/diagnostics/runtime.uc" get-system-info > "$WORK_DIR/status.json"
    ucode -e '
        let status = json(require("fs").readfile(ARGV[0]));
        assert(status.direct_proxy_enabled == int(ARGV[1]), "unexpected Direct Proxy status");
    ' "$WORK_DIR/status.json" "$1"
}

printf 'forkop.settings.direct_proxy_enabled=1\n' > "$FORKOP_UCI_STATE_FILE"
check_direct_proxy_status 1
[ -s "$FORKOP_RUNTIME_STATE_DIR/system-info-xrust.json" ]
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/action.uc" component-action direct_proxy disable
[ ! -e "$FORKOP_RUNTIME_STATE_DIR/system-info-xrust.json" ]
check_direct_proxy_status 0
