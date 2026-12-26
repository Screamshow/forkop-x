#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
SOURCE="${FORKOP_ACTION_SOURCE:-$ROOT/forkop/files/usr/lib/components/action.uc}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Exercise the real metadata parser and rollback checks. Only the repository,
# archive I/O and package manager are simulated.
cat > "$work/test.uc" <<'UCODE'
function as_string(v) { return v == null ? "" : "" + v; }
function is_apk() { return false; }
function check(ok, label) { if (!ok) { warn(label + "\n"); exit(1); } }
let tmp_dir = "/tmp/fixture";
let provider = tmp_dir + "/libgcc1_13.3.ipk", direct = tmp_dir + "/libgcc_13.3.ipk";
let archives = [provider], staged_package_metadata_cache = {};
let provides = "other, libgcc (= 13.3)", revision = 1, reads = 0;
let fs = { stat: path => ({ inode: path == provider ? revision : 100, size: 10, mtime: 1, ctime: 1 }) };
function ipk_unpacked_bytes(path) { return 64; }
function ensure_repository_indexes() { return true; }
function command_from_args(args) { return join(" ", args); }
function command_output_from_args(args) {
    check(join(" ", args) == "opkg print-architecture", "unexpected opkg command");
    return "arch test_arch 10";
}
function shell_quote(s) { return s; }
function limited_download_command(s) { return s; }
function run_logged(label, command) {
    check(command == "cd /tmp/fixture && opkg download libgcc", "wrong requested package");
    return true;
}
function command_output(command) {
    if (index(command, "control.tar.gz") >= 0) {
        reads++;
        let is_provider = index(command, provider) >= 0;
        check(is_provider || index(command, direct) >= 0, "unexpected IPK");
        return "Package: " + (is_provider ? "libgcc1" : "libgcc") +
            "\nVersion: 13.3\nArchitecture: test_arch\nProvides: " + (is_provider ? provides : "") + "\n";
    }
    check(index(command, "*.ipk") >= 0, "search real archive names");
    return join("\n", archives);
}
UCODE
for name in file_nonempty staged_package_metadata staged_package_field staged_package_info ipk_provides stage_repository_package; do
    sed -n "/^function $name(/,/^}/p" "$SOURCE" >> "$work/test.uc"
done
cat >> "$work/test.uc" <<'UCODE'
check(ipk_provides("other, libgcc (= 13.3)", "libgcc"), "versioned provides");
check(!ipk_provides("libgcc1", "libgcc"), "no prefix match");
check(stage_repository_package("libgcc", "").name == "libgcc1", "downloaded provider accepted");
check(stage_repository_package("libgcc", "13.3") == null, "virtual provider cannot stand in for rollback");
check(reads == 1, "unchanged staged provider metadata was not reused");
provides = "unrelated"; revision++;
check(stage_repository_package("libgcc", "") == null, "unrelated package rejected");
check(reads == 2, "replaced staged package metadata remained stale");
archives = [direct];
check(stage_repository_package("libgcc", "").name == "libgcc", "ordinary package accepted");
provides = "libgcc"; revision++; archives = [provider, direct];
check(stage_repository_package("libgcc", "13.3").path == direct, "rollback must find exact package after provider");
check(stage_repository_package("libgcc", "13.2") == null, "wrong rollback version accepted");
print("PASS: IPK virtual providers, metadata reuse and exact rollback identity\n");
UCODE
ucode "$work/test.uc"
