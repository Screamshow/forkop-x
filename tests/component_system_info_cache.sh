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
export FORKOP_TORRSERVER_DIRECT_INIT="$WORK_DIR/bin/torrserver-init"
export PATH="$WORK_DIR/bin:$PATH"
unset FORKOP_SYSTEM_INFO_CACHE_FILE

cat > "$FORKOP_TORRSERVER_DIRECT_INIT" <<'INIT'
#!/bin/sh
case "$1" in
    enabled|running|stop|disable) exit 0 ;;
    *) exit 1 ;;
esac
INIT
cat > "$WORK_DIR/bin/nft" <<'NFT'
#!/bin/sh
[ "$*" = 'list tables' ]
NFT
chmod +x "$FORKOP_TORRSERVER_DIRECT_INIT" "$WORK_DIR/bin/nft"

check_torrserver_status() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/diagnostics/runtime.uc" get-system-info > "$WORK_DIR/status.json"
    ucode -e '
        let status = json(require("fs").readfile(ARGV[0]));
        assert(status.torrserver_direct_enabled == int(ARGV[1]), "unexpected TorrServer Direct status");
    ' "$WORK_DIR/status.json" "$1"
}

printf 'forkop.settings.torrserver_direct_enabled=1\n' > "$FORKOP_UCI_STATE_FILE"
check_torrserver_status 1
[ -s "$FORKOP_RUNTIME_STATE_DIR/system-info-xrust.json" ]
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/action.uc" component-action torrserver_direct disable
[ ! -e "$FORKOP_RUNTIME_STATE_DIR/system-info-xrust.json" ]
check_torrserver_status 0
