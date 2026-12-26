#!/bin/sh
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB=${FORKOP_LIB:-$ROOT/forkop/files/usr/lib}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
ucode -L "$LIB" -e '
let fs=require("fs"), identity=require("xrust.cache_identity"), base=ARGV[0]+"/custom.db";
let other=ARGV[0]+"/independent.db";
let store=base+".forkop-rust-x", separate=other+".forkop-rust-x";
fs.writefile(base,"legacy store");
fs.writefile(store,"existing mappings");
fs.writefile(separate,"other mappings");
let inode=fs.stat(store).inode;
// Forkop 2.7.6 and current Xrust releases share the same configured store.
// Simulate an update, writes by the new core, then a downgrade.
let current=split(trim(fs.readfile(ARGV[2])), " ")[0];
assert(match(current, /^[0-9]+\.[0-9]+\.[0-9]+$/), "invalid Xrust pin");
let expected="existing mappings";
for(let v in ["1.14.2-rust-x.0.0.17", current, "1.14.2-rust-x.0.0.17", current]) {
    let path=identity.path(base,v);
    assert(path == store && identity.path(base) == store, "changed Xrust cache path");
    assert(fs.stat(path).inode == inode && fs.readfile(path) == expected, "FakeIP mappings lost");
    assert(identity.path(other,v) == separate && fs.readfile(separate) == "other mappings", "distinct bases aliased");
    assert(fs.readfile(base) == "legacy store", "legacy store overwritten");
    if(v == current && expected == "existing mappings") {
        expected = "updated mappings";
        fs.writefile(path,expected);
    }
}
// Transition completion must not discard either an old store or a candidate
// store that already existed before a failed switch.
let action=fs.readfile(ARGV[1]);
if(index(action,"cleanup_previous")>=0) die("component action still deletes family databases\n");
print("PASS: stable Xrust FakeIP store across upgrade and rollback, independent bases preserved\n");
' "$WORK" "$LIB/components/action.uc" "$ROOT/forkop/xrust-pin"
