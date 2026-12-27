#!/bin/sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export FORKOP_LIB="$ROOT/forkop/files/usr/lib"
export FORKOP_UCI_CONFIG_DIR="$WORK/config" FORKOP_UCI_SAVE_DIR="$WORK/save"
export FORKOP_RUNTIME_STATE_DIR="$WORK/state" FORKOP_UI_STATE_DIR="$WORK/state"
export FORKOP_UI_SUBSCRIPTION_ACTION_DIR="$WORK/state/subscriptions"
export FORKOP_UI_COMPONENT_ACTION_DIR="$WORK/state/components"
export FORKOP_SUBSCRIPTION_APPLY_ERROR_FILE="$WORK/state/subscription-apply-error.json"
export FORKOP_RUNTIME_CONFIG_ERROR_FILE="$WORK/state/config-error"
unset FORKOP_UCI_STATE_FILE
mkdir -p "$WORK/config" "$WORK/save" "$WORK/state"
cfg="$WORK/config/forkop"
error=$FORKOP_SUBSCRIPTION_APPLY_ERROR_FILE
{
    cat <<'UC'
let fs = require("fs"), uci_core = require("core.uci");
let common = require("core.common"), connections = require("config.connections");
let subscription_failure_detail = null, RUNTIME_STATE_DIR = getenv("FORKOP_RUNTIME_STATE_DIR");
function ensure_dir() {}
const CONFIG_FILE = getenv("FORKOP_UCI_CONFIG_DIR") + "/forkop";
const SUBSCRIPTION_APPLY_ERROR_FILE = getenv("FORKOP_SUBSCRIPTION_APPLY_ERROR_FILE");
const POST_START_LATENCY_FILE = CONFIG_FILE + ".none";
function mark_pending_reload_if_config_changed() {}
function schedule_automatic_latency_after_runtime() {}
UC
    sed -n '/^function \(as_string\|read_json_file\|remove_file\|external_config_fingerprint\|retire_subscription_error\|finish_reload_status\)(/,/^}/p' "$FORKOP_LIB/service/lifecycle.uc"
    sed -n '/^function subscription_record_result(/,/^}/p' "$FORKOP_LIB/components/updates.uc"
    echo 'if (ARGV[0] == "record") subscription_record_result(false, "Other", "2");
          else finish_reload_status(int(ARGV[0]), ARGV[1] || external_config_fingerprint(), false);'
} >"$WORK/reload.uc"
reload() { ucode -L "$FORKOP_LIB" "$WORK/reload.uc" "$@"; }
alert() {
    printf '{"state":"%s","reason":"apply_failed","section":"%s"}\n' "${2:-unknown}" "$1" >"$error"
}
visible() {
    ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/ui.uc" get-ui-state >"$WORK/ui.json"
    ucode -e '
        let state = json(require("fs").readfile(ARGV[0]));
        assert(exists(state, "subscription_error"));
        assert(!state.subscription_error?.source_key, "private source key leaked");
        assert((state.subscription_error != null) == (ARGV[1] == "yes"), "unexpected subscription alert");
    ' "$WORK/ui.json" "$1"
}
cat >"$cfg" <<'UCI'
config settings 'settings'
config section 'Main'
    option action 'connection'
    list selector_proxy_links 'synthetic'
UCI
cp "$cfg" "$WORK/manual"
alert ""
visible no
test -s "$error"
reload 1
test -s "$error"
reload 0 changed
test -s "$error"
reload 0
test ! -e "$error"
visible no
alert Main recovery_failed
visible yes
reload 0
test ! -e "$error"
cat >>"$cfg" <<'UCI'
config section 'Other'
    option action 'connection'
config subscription_url 'src'
    option section 'Other'
    option url 'https://fixture.invalid/sub'
UCI
alert Other
visible yes
reload 0
test -s "$error"
alert ""
reload 0
test -s "$error"
alert Main
visible no
reload 0
test ! -e "$error"
cp "$cfg" "$WORK/first"
cat >>"$cfg" <<'UCI'
config subscription_url 'second'
    option section 'Other'
    option url 'https://fixture.invalid/second'
UCI
reload record
grep -q source_key "$error"
if grep -q fixture.invalid "$error"; then exit 1; fi
visible yes
sed -i '/^config subscription_url .*src/,/fixture.invalid\/sub/d' "$cfg"
reload 0
test -s "$error"
cp "$WORK/first" "$cfg"
visible no
reload 0
test ! -e "$error"
alert Other
cp "$WORK/manual" "$cfg"
reload 0
test ! -e "$error"
echo "    list subscription_urls 'https://fixture.invalid/legacy'" >>"$cfg"
alert Main
reload 0
test -s "$error"
echo "    option enabled '0'" >>"$cfg"
reload 0
test ! -e "$error"
alert Main
echo 'invalid uci data' >"$cfg"
reload 0
test -s "$error"
echo 'Subscription alert UI, removal, scope and failed reload checks passed'
