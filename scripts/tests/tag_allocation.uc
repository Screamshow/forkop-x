// ucode -L forkop/files/usr/lib scripts/tests/tag_allocation.uc
let common = require("core.common");
let taken = { "group": true, "group-2": true };
let reference = { ...taken };
function allocate(base) {
    let tag = common.allocate_tag(base, taken);
    base = base || "server";
    let expected = base;
    for (let i = 1; reference[expected]; i++)
        expected = base + "-" + i;
    assert(tag == expected, "expected " + expected + ", got " + tag);
    reference[tag] = true;
    return tag;
}
function release(tag) {
    common.release_tag(tag, taken);
    delete reference[tag];
}

for (let base in [ null, "", "group", "group", "group-1", "group-1", "group-17", "group" ])
    allocate(base);
release("group-2");
release("group-1");
assert(allocate("group") == "group-1");
assert(allocate("group") == "group-2");
release("group");
assert(allocate("group") == "group");
assert(allocate("group") == "group-5");

// Compare the previous first-free contract after repeated Xray retagging.
let pool = [ "a", "a-1", "a-1-2", "a-12", "a-2", "a-02", "a-3", "a-b", "a-b-7" ];
let generated = [];
for (let i = 0; i < 1000; i++) {
    if (i % 3 == 2) {
        let index = (i * 13) % length(generated);
        release(generated[index]);
        splice(generated, index, 1);
    }
    push(generated, allocate(pool[(i * 17) % length(pool)]));
}
assert(length(keys(reference)) == length(keys(taken)));

// Keep the legacy first overflow name but never return it twice.
let dense = { "node": 100000 };
assert(common.allocate_tag("node", dense) == "node-overflow");
assert(common.allocate_tag("node", dense) == "node-100001");
print("Reserved names, suffix collisions, retagging and overflow passed\n");
