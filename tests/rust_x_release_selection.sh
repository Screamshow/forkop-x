#!/bin/sh
set -eu
# Full installs the exact Xrust pin of the selected Forkop release. Exercise
# the production manifest resolver without starting an update or using HTTP.
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
LIB="$ROOT/forkop/files/usr/lib"
ACTION="$LIB/components/action.uc"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cat >"$work/check.uc" <<'UC'
let constants = require("core.constants");
const FORKOP_MIRROR_BASE_URL = "https://mirror.51343.ru";
const FORKOP_VERSION = "3.0.0";
const LEGACY_XRUST_RELEASE = "0.0.44";
const base = FORKOP_MIRROR_BASE_URL + "/forkop/rust-x/releases/";
let manifests = {}, arch, apk;
function http_get(url) {
    assert(manifests[url] != null, "unexpected manifest URL: " + url);
    return sprintf("%J", manifests[url]);
}
function read_openwrt_release_value(key) {
    assert(key == "DISTRIB_ARCH", key);
    return arch;
}
function is_apk() { return apk; }
function stage_xrust_package(asset, expected) {
    assert(asset.version == expected, "wrong staged version");
    return { name: asset.package, version: asset.version, path: asset.url };
}
function action_fail(component, action, reason) { die(reason); }
UC
for fn in as_string parse_json_object resolve_xrust_release forkop_release_requires_xrust valid_xrust_pin stage_forkop_xrust; do
    sed -n "/^function $fn(/,/^}/p" "$ACTION" >>"$work/check.uc"
done
cat >>"$work/check.uc" <<'UC'
function asset(pkg, version, cpu, format) {
    let v = version + (format == "apk" ? "-r1" : "-1");
    let name = pkg + "_" + v + "_" + cpu + "." + format;
    return { package: pkg, version: v, architecture: cpu, format, name, file: name,
        size: 4893243, sha256: "04cae7029b984e2635eb45254f4d4d69285805e8ea34609f0b352df866c86ad3",
        url: base + version + "/" + name };
}
function manifest(pkg, version) {
    let assets = [];
    for (let cpu in ["mipsel_24kc", "aarch64_generic", "aarch64_cortex-a73", "aarch64_cortex-a53", "x86_64"]) {
        push(assets, asset(pkg, version, cpu, "apk"));
        if (cpu != "aarch64_cortex-a73" && cpu != "x86_64")
            push(assets, asset(pkg, version, cpu, "ipk"));
    }
    let catalog = { schema: 1, name: pkg, version, minimum_forkop_major: 3, package_revision: 1, assets };
    manifests[base + version + "/manifest.json"] = catalog;
    return catalog;
}
let catalog = manifest("xrust", "0.0.73");
manifest("rust-x", "0.0.72");
function select_package(cpu, format, expected) {
    arch = cpu;
    apk = format == "apk";
    let r = resolve_xrust_release("0.0.73", 1);
    if (expected == null) {
        assert(r == null, "unexpected package for " + cpu + " " + format);
        return;
    }
    assert(r != null && r.architecture == expected && r.format == format, cpu + " " + format);
    assert(r.version == (apk ? "0.0.73-r1" : "0.0.73-1") && r.package == "xrust", "selected package");
    assert(r.size == 4893243 && length(r.sha256) == 64 && r.url == base + "0.0.73/" + r.name, "metadata");
}
for (let cpu in ["mipsel_24kc", "aarch64_generic", "aarch64_cortex-a53"])
    for (let format in ["apk", "ipk"]) select_package(cpu, format, cpu);
select_package("aarch64", "apk", "aarch64_cortex-a53");
select_package("aarch64_cortex-a73", "apk", "aarch64_cortex-a73");
select_package("aarch64_cortex-a73", "ipk", null);
select_package("x86_64", "apk", "x86_64");
select_package("x86_64", "ipk", null);
select_package("mips_24kc", "ipk", null);

arch = "aarch64_cortex-a53";
for (let channel in ["3.1.0", "3.1.0-canary.2"]) {
    apk = channel == "3.1.0";
    let suffix = apk ? "-r1" : "-1";
    let release = { xrust_version: "0.0.73", xrust_revision: 1 };
    let plan = stage_forkop_xrust(release, { name: "rust-x", version: "0.0.72" + suffix }, channel);
    assert(plan.pin == "0.0.73" && !plan.legacy && plan.target.name == "xrust" &&
        plan.target.version == "0.0.73" + suffix, "wrong pin for " + channel);
    assert(plan.rollback.name == "rust-x" && plan.rollback.version == "0.0.72" + suffix &&
        plan.rollback.replacement.path == plan.target.path, "wrong rollback for " + channel);
    assert(stage_forkop_xrust(release, plan.target, channel) == null, "same version restaged");
}
assert(resolve_xrust_release("../0.0.73", 1) == null, "path traversal");
assert(resolve_xrust_release("0.0.73", 2) == null, "wrong revision");
catalog.version = "0.0.72";
assert(resolve_xrust_release("0.0.73", 1) == null, "wrong manifest version");
catalog.version = "0.0.73";
let good = asset("xrust", "0.0.73", arch, "ipk");
for (let bad in [
    { ...good, url: "https://example.com/" + good.name },
    { ...good, package: "rust-x" }, { ...good, file: "../" + good.name },
    { ...good, sha256: "invalid" }, { ...good, size: 0 },
    { ...asset("xrust", "0.0.72", arch, "ipk"), url: base + "0.0.73/xrust_0.0.72-1_" + arch + ".ipk" }
]) {
    catalog.assets = [bad];
    assert(resolve_xrust_release("0.0.73", 1) == null, "invalid asset accepted: " + sprintf("%J", bad));
}
UC
FORKOP_LIB="$LIB" ucode -L "$LIB" "$work/check.uc"

grep -Fq 'forkop_releases: [ "components/action.uc", "forkop-releases", 0 ]' "$ROOT/forkop/files/usr/bin/forkop" ||
    fail 'forkop_releases command is missing'
for args in 'sing_box install_x 0.0.25' 'sing_box install_rust_x 0.0' 'sing_box install_rust_x 0.0.25' 'sing_box install 0.0.25' 'zapret_manager install 0.0.25' 'forkop install 3.2'; do
    # shellcheck disable=SC2086
    if FORKOP_LIB="$LIB" ucode -L "$LIB" "$LIB/components/updates.uc" component-action-async $args >"$work/async.json" 2>&1; then
        fail "version accepted for: $args"
    fi
    grep -Fq 'Invalid release selection' "$work/async.json" || fail "unexpected rejection for $args: $(cat "$work/async.json")"
done

echo 'Full Xrust release selection and rollback: OK'
