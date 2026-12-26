#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export FORKOP_LIB="$ROOT/forkop/files/usr/lib"
export FORKOP_UCI_STATE_FILE="$WORK/uci.state" TMP_SING_BOX_FOLDER="$WORK/core"
export TMP_SUBSCRIPTION_FOLDER="$WORK/ram" FORKOP_RUNTIME_STATE_DIR="$WORK/state"
export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$WORK/flash"
mkdir "$WORK/ram" "$WORK/flash"
cat > "$WORK/uci.state" <<'STATE'
forkop.settings=settings
forkop.test=section
forkop.test.enabled=1
forkop.test.action=connection
forkop.test.subscription_urls=https://a.invalid/list https://b.invalid/list
STATE

# Use the module up to its CLI dispatcher, replacing only the I/O counters.
sed '/^let mode = ARGV\[0\]/,$d' "$FORKOP_LIB/subscription/cache.uc" > "$WORK/test.uc"
cat >> "$WORK/test.uc" <<'UC'
let parser = subscription_parser();
let original = source_cache;
let reads = 0, repairs = 0, publishes = 0;
source_cache = {
    ...original,
    read: function(dir, name, text) {
        if (dir == TMP_SUBSCRIPTION_FOLDER)
            reads++;
        return original.read(dir, name, text);
    },
    publish: function(path, payload, profile, text) {
        if (index(path, TMP_SUBSCRIPTION_FOLDER + "/") == 0)
            publishes++;
        return original.publish(path, payload, profile, text);
    }
};
parser_module = {
    ...parser,
    repair_cached_outbounds: function(nodes, format) {
        repairs++;
        return parser.repair_cached_outbounds(nodes, format);
    }
};
let sections = uci_sections(), section = sections[0];
let urls = connections.subscription_urls(section);
assert(length(urls) == 2);
function seed(dir, slot, which, tag, metadata) {
    let profile = { url: urls[which - 1], user_agent: "INCY/3.2.8", hwid: "", metadata };
    let node = { type: "socks", tag, server: tag + ".invalid", server_port: 1080 };
    assert(original.publish(source_json_path(dir, source_id("test", slot)), {outbounds:[node]}, profile));
}
let ram = TMP_SUBSCRIPTION_FOLDER, flash = FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR;
let a = {label:"A", description:"first"}, b = {label:"B", description:"second"};
// Swap RAM-only slots. A lacks metadata, so its matching flash profile
// supplies the label but must not overwrite the newer RAM endpoint.
seed(ram, 1, 2, "fresh-b", b);
seed(ram, 2, 1, "fresh-a", null);
seed(flash, 2, 1, "old-a", a);
for (let phase in ["relocated", "unchanged"]) {
    reads = repairs = publishes = 0;
    let state = {restored:{}, phase:"runtime", no_refresh:true};
    assert(recover_subscription_sources_for_sections(sections, state.restored));
    prepare_subscription_cache_section(state, section);
    assert(!state.startup_blocked && !state.startup_blocked_sections);
    print(phase, ": reads=", reads, " repairs=", repairs, " publishes=", publishes, "\n");
    assert(reads == 4 && repairs == 2 && publishes == 2, "duplicate source preparation");
    assert(original.read(ram, source_id("test", 1)).payload.outbounds[0].tag == "fresh-a");
    assert(original.read(ram, source_id("test", 2)).payload.outbounds[0].tag == "fresh-b");
    let labels = load_cache(FORKOP_SECTION_CACHE_DIR, "test").subscriptionMetadata;
    assert(labels[0].label == "A" && labels[1].label == "B");
    assert(persist_recovered_subscription_sources(sections));
}
let state = {restored:{}, phase:"runtime", no_refresh:true};
assert(recover_subscription_sources_for_sections(sections, state.restored));
repairs = 0;
seed(ram, 1, 1, "new-a", {label:"new", description:"changed"});
seed(ram, 2, 1, "wrong-url", a);
prepare_subscription_cache_section(state, section);
assert(repairs == 2, "changed files must go through repair");
assert(original.read(ram, source_id("test", 1)).payload.outbounds[0].tag == "new-a");
assert(original.read(ram, source_id("test", 2)).payload.outbounds[0].tag == "fresh-b");
let labels = load_cache(FORKOP_SECTION_CACHE_DIR, "test").subscriptionMetadata;
assert(labels[0].label == "new" && labels[1].label == "B");
// Two slots with the same profile can have distinct payloads and labels.
// The first has no flash backup. Never attach the second slot's metadata.
let first = source_id("test", 1);
seed(ram, 1, 1, "current", null);
assert(fs.unlink(source_json_path(flash, first)));
seed(flash, 2, 1, "duplicate", b);
assert(restore_persistent_subscription_cache(first, ram, flash, urls[0], "INCY/3.2.8", "", SUBSCRIPTION_USER_AGENT));
let restored = original.read(ram, first);
assert(restored.profile.metadata == null && restored.payload.outbounds[0].tag == "current");
// After relocation the destination's stale flash record is the duplicate.
seed(ram, 1, 2, "fresh-b", b);
seed(ram, 2, 1, "fresh-a", null);
seed(flash, 1, 1, "duplicate", {label:"wrong", description:"duplicate"});
assert(fs.unlink(source_json_path(flash, source_id("test", 2))));
// Keep the section cache too. Its previous first slot also has a stale label.
assert(load_cache(FORKOP_SECTION_CACHE_DIR, "test").subscriptionMetadata[0].label == "new");
state = {restored:{}, phase:"runtime", no_refresh:true};
assert(recover_subscription_sources_for_sections(sections, state.restored));
prepare_subscription_cache_section(state, section);
labels = load_cache(FORKOP_SECTION_CACHE_DIR, "test").subscriptionMetadata;
assert(length(labels) == 1 && labels[0].label == "B", "destination flash metadata leaked after relocation");
print("PASS subscription relocation, metadata and concurrent replacement\n");
UC
ucode -L "$FORKOP_LIB" "$WORK/test.uc"
