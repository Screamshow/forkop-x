#!/bin/bash
# Execute the real nft candidate preparation with an unchanged restart plan.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIFECYCLE=${FORKOP_TEST_LIFECYCLE:-$ROOT/forkop/files/usr/lib/service/lifecycle.uc}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/candidate.uc" <<'UC'
const UPDATES_UC = "updates";
const RELOAD_STATE_SNAPSHOT_FILE = "fixture";
let events = [];
function log_message() {}
function nft_candidate_begin() { push(events, "begin"); return true; }
function nft_rebuild_runtime() { push(events, "rebuild"); return 0; }
function nft_candidate_finish(commit) { assert(commit === false); push(events, "discard"); }
function abort_reload(status, changed) { return status; }
function module_status_with_env(module, args, env) {
    assert(module == UPDATES_UC && args[0] == "snapshot-list-files");
    assert(env.FORKOP_LIST_CHANGE_ROLLBACK_DIR == "fixture.lists");
    push(events, "snapshot");
    return 0;
}
function command_env(env) { return env.FORKOP_PREPARED_LIST_NFT_FILE; }
function module_command(module, args) {
    assert(module == UPDATES_UC && args[0] == "prepare-cached-list-nft");
    return args[0];
}
function command_capture(command) {
    assert(command == "fixture.lists.nft prepare-cached-list-nft");
    push(events, "prepare");
    return { status:int(ARGV[2] || 0), output:"unchanged" };
}
function module_status(module, args) {
    assert(module == UPDATES_UC && args[0] == "apply-prepared-list-nft");
    assert(args[1] == "fixture.lists.nft");
    push(events, "apply");
    return int(ARGV[1]);
}
UC
sed -n '/^function module_success(/,/^}/p' "$LIFECYCLE" >> "$WORK/candidate.uc"
cat >> "$WORK/candidate.uc" <<'UC'
function prepare() {
    let plan = { needs_nft_rebuild: 1, needs_list_update: 0, changed_list: 0 };
    let nft_list_update_sources = int(ARGV[0]);
    let reason = "restart", status = 0, runtime_changed = false;
    let list_change_rollback_dir = "", staged_singbox_config = "", staged_singbox_backup = "";
UC
sed -n '/^    let prepared_list_nft = "";/,/^    let list_materialization_prepared =/p' "$LIFECYCLE" >> "$WORK/candidate.uc"
awk '/^    if \(plan.needs_nft_rebuild == 1\)/ { active=1 } active && /        \/\/ Inline\/source-aware/ { exit } active { print }' "$LIFECYCLE" >> "$WORK/candidate.uc"
cat >> "$WORK/candidate.uc" <<'UC'
    }
    return 0;
}
let status = prepare();
print(join(",", events), " status=", status, "\n");
UC
[ "$(ucode "$WORK/candidate.uc" 1 0)" = 'snapshot,prepare,begin,rebuild,apply status=0' ]
[ "$(ucode "$WORK/candidate.uc" 1 7)" = 'snapshot,prepare,begin,rebuild,apply,discard status=1' ]
[ "$(ucode "$WORK/candidate.uc" 1 0 7)" = 'snapshot,prepare status=7' ]
[ "$(ucode "$WORK/candidate.uc" 0 0)" = 'begin,rebuild status=0' ]
echo 'restart cache candidate checks passed'
