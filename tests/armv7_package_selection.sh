#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
sed '/^main "\$@"$/d' "$ROOT/install.sh" > "$work/installer.sh"
action="$ROOT/forkop/files/usr/lib/components/action.uc"
arch=arm_cortex-a9_vfpv3-d16
mirror=https://mirror.51343.ru

# Exercise the updater's pinned target and rollback selection with isolated catalogs.
cat > "$work/luCI.uc" <<'UC'
let fs = require("fs");
let source = fs.readfile(ARGV[0]);
function extract(name) {
    let start = index(source, "function " + name + "(");
    assert(start >= 0, name);
    let tail = substr(source, start);
    return substr(tail, 0, index(tail, "\n}") + 2);
}
let code = "const FORKOP_MIRROR_BASE_URL = " + sprintf("%J", ARGV[1]) + ";\n" +
    "const target = json(" + sprintf("%J", fs.readfile(ARGV[2])) + ");\n" +
    "const rollback = json(" + sprintf("%J", fs.readfile(ARGV[3])) + ");\n" +
    "const format = " + sprintf("%J", ARGV[4]) + ";\n" +
    "const arch = " + sprintf("%J", ARGV[5]) + ";\n" +
    "const lite = target.name == 'rust-x-lite';\n" +
    "const constants = { XRUST_PACKAGE: target.name, FORKOP_LITE: lite, XRUST_RELEASE_PATH: lite ? '/forkop/lite/rust-x' : '/forkop/rust-x' };\n" +
    "function as_string(v) { return v == null ? '' : '' + v; }\n" +
    "function read_openwrt_release_value(key) { assert(key == 'DISTRIB_ARCH'); return arch; }\n" +
    "function is_apk() { return format == 'apk'; }\n" +
    "function http_get(url) { let base = FORKOP_MIRROR_BASE_URL + constants.XRUST_RELEASE_PATH + '/releases/'; for (let catalog in [target, rollback]) if (url == base + catalog.version + '/manifest.json') return sprintf('%J', catalog); assert(false, url); }\n" +
    "function parse_json_object(value) { return json(value); }\n" +
    "function stage_xrust_package(asset, expected) { assert(asset.version == expected); return asset; }\n" +
    "function action_fail(component, action, message) { die(message); }\n" +
    join("\n", map(["resolve_xrust_release", "forkop_release_requires_xrust", "valid_xrust_pin", "stage_forkop_xrust"], extract)) + "\n" +
    "let current = rollback.version + (is_apk() ? '-r' : '-') + rollback.package_revision;\n" +
    "let plan = stage_forkop_xrust({ xrust_version: target.version, xrust_revision: target.package_revision }, current, '3.1.6');\n" +
    "for (let asset in [plan.target, plan.rollback]) assert(asset.package == target.name && asset.architecture == arch && asset.format == format, 'wrong package selected');\n" +
    "print(plan.target.name);\n";
loadstring(code)();
UC

for package in rust-x rust-x-lite; do
    case "$package" in
        rust-x) path=/forkop/rust-x ;;
        *) path=/forkop/lite/rust-x ;;
    esac
    python3 - "$work" "$package" "$mirror$path" "$arch" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import sys

directory, package, base, architecture = sys.argv[1:]
for pin in ('0.0.57', '0.0.58'):
    assets = []
    for arch in ('aarch64_cortex-a53', architecture):
        for fmt, revision in (('apk', 'r1'), ('ipk', '1')):
            version = f'{pin}-{revision}'
            name = f'{package}_{version}_{arch}.{fmt}'
            assets.append(dict(package=package, version=version, architecture=arch,
                               format=fmt, name=name, url=f'{base}/releases/{pin}/{name}',
                               sha256='a' * 64, size=24000, installed_size=48000))
    artifact_root = os.getenv('XRUST_ARMV7_PACKAGE_ROOT')
    if pin == '0.0.58' and artifact_root:
        package_dir = Path(artifact_root) / ('lite' if package.endswith('-lite') else 'full')
        packaged = json.loads((package_dir / 'openwrt-manifest.json').read_text())
        assert packaged['version'] == pin
        assets = [asset for asset in assets if asset['architecture'] != architecture]
        for asset in packaged['assets']:
            name = asset['file']
            data = (package_dir / name).read_bytes()
            assert len(data) == asset['size'] and hashlib.sha256(data).hexdigest() == asset['sha256']
            assets.append(dict(asset, name=name, url=f'{base}/releases/{pin}/{name}'))
    # Simulate the published catalog's signature flag. Local APKs are unsigned.
    manifest = dict(schema=1, name=package, version=pin, package_revision=1,
                    minimum_forkop_major=3, apk_signed=True, assets=assets)
    (Path(directory) / f'{pin}.json').write_text(json.dumps(manifest))
PY
    for format in apk ipk; do
        revision=1
        [ "$format" != apk ] || revision=r1
        expected="${package}_0.0.58-${revision}_$arch.$format"
        (
            . "$work/installer.sh"
            TMP_DIR="$work"
            MIRROR_BASE_URL="$mirror"
            if [ "$package" = rust-x-lite ]; then parse_args --edition lite; else parse_args; fi
            PKG_IS_APK=0
            [ "$format" != apk ] || PKG_IS_APK=1
            SING_BOX_INSTALL_VARIANT=rust-x
            FORKOP_XRUST_VERSION=0.0.58
            FORKOP_XRUST_REVISION=1
            read_openwrt_release_value() { [ "$1" = DISTRIB_ARCH ] && printf '%s\n' "$arch"; }
            temporary_available_space_kb() { printf '65536\n'; }
            http_get() {
                [ "$1" = "$mirror$path/releases/0.0.58/manifest.json" ] &&
                    cat "$work/0.0.58.json"
            }
            prepare_core_package_plan
            [ "$core_url" = "$mirror$path/releases/0.0.58/$expected" ]
        )
        selected="$(ucode "$work/luCI.uc" "$action" "$mirror" "$work/0.0.58.json" "$work/0.0.57.json" "$format" "$arch")"
        [ "$selected" = "$expected" ]
        printf 'PASS %s %s installer and LuCI backend\n' "$package" "$format"
    done
done
