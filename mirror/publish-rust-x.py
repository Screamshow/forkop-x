#!/usr/bin/env python3
"""Publish a verified Rust X release directory to the Forkop mirror."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil

import os
import sys
import tempfile

BASE = 'https://mirror.51343.ru/forkop/rust-x'
LITE_BASE = 'https://mirror.51343.ru/forkop/lite/rust-x'


def atomic_json(path, data):
    fd, pending = tempfile.mkstemp(prefix='.' + path.name + '-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as output:
            json.dump(data, output, indent=2)
            output.write('\n')
        os.chmod(pending, 0o644)
        os.replace(pending, path)
    finally:
        if os.path.exists(pending):
            os.unlink(pending)


def build_catalog(root):
    releases = []
    for manifest in root.glob('releases/*/manifest.json'):
        try:
            release = json.loads(manifest.read_text(encoding='utf-8'))
            # 2.x uses this catalog to offer manually selectable core builds.
            if release.get('minimum_forkop_major', 2) != 2:
                continue
            version = release['version']
            if not isinstance(version, str) or not re.fullmatch(r'\d+\.\d+\.\d+', version):
                raise ValueError('Invalid version')
            if manifest.parent.name != version:
                raise ValueError('Directory/version mismatch')
            assets, seen = [], set()
            for asset in release['assets']:
                arch, fmt = asset['architecture'], asset['format']
                name = asset['file']
                if not re.fullmatch(r'[A-Za-z0-9_+-]+', arch) or fmt not in ('apk', 'ipk'):
                    raise ValueError('Invalid architecture/format')
                if (asset['package'] != 'rust-x' or
                        not re.fullmatch(re.escape(version) + r'-(?:r)?[0-9]+', asset['version']) or
                        name != f'rust-x_{asset["version"]}_{arch}.{fmt}' or (arch, fmt) in seen):
                    raise ValueError('Invalid or duplicate package identity')
                package = manifest.parent / name
                if package.is_symlink() or package.resolve().parent != manifest.parent.resolve():
                    raise ValueError('Package escapes release directory')
                if package.stat().st_size != asset['size']:
                    raise ValueError(f'Size mismatch: {name}')
                if hashlib.sha256(package.read_bytes()).hexdigest() != asset['sha256']:
                    raise ValueError(f'Checksum mismatch: {name}')
                seen.add((arch, fmt))
                assets.append({**asset, 'name': name, 'url': f'{BASE}/releases/{version}/{name}'})
            if not assets:
                raise ValueError('No packages')
            releases.append({'version': version,
                'manifest_url': f'{BASE}/releases/{version}/manifest.json',
                'architectures': sorted({a['architecture'] for a in assets}),
                'formats': sorted({a['format'] for a in assets}), 'assets': assets})
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f'Skipping {manifest}: {error}', file=sys.stderr)
    releases.sort(key=lambda r: tuple(map(int, r['version'].split('.'))), reverse=True)
    return {'schema': 1, 'name': 'rust-x', 'releases': releases}


def write_catalog(root):
    catalog = build_catalog(root)
    if not catalog['releases']:
        raise ValueError('No verified releases; existing catalog preserved')
    atomic_json(root / 'releases.json', catalog)
    print(f'Published {len(catalog["releases"])} verified Rust X releases')


def publish_native_archive(source, target, catalog):
    names = [asset['name'] for asset in catalog['assets']]
    names += ['openwrt-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']

    def verify_existing():
        if (json.loads((target / 'manifest.json').read_text()) != catalog or
                any((target / name).read_bytes() != (source / name).read_bytes() for name in names)):
            raise ValueError('Refusing to replace an immutable native Xrust archive')

    if target.exists():
        verify_existing()
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.xrust-', dir=target.parent) as temporary:
        staged = Path(temporary) / target.name
        staged.mkdir(mode=0o755)
        for name in names:
            shutil.copyfile(source / name, staged / name)
        atomic_json(staged / 'manifest.json', catalog)
        try:
            staged.rename(target)
        except OSError:
            if not target.is_dir():
                raise
            verify_existing()


def publish_lite_archive(source, destination, manifest, revision):
    """Archive the exact Lite packages already verified by the paired publisher."""
    version = manifest['version']
    assets = [dict(asset, name=asset['file'],
                   url=f'{LITE_BASE}/releases/{version}/{asset["file"]}')
              for asset in manifest['assets']]
    assets.sort(key=lambda asset: (asset['architecture'], asset['format']))
    catalog = dict(manifest, schema=1, name='rust-x-lite', package_revision=revision, assets=assets)
    publish_native_archive(source, destination / 'releases' / version, catalog)


def complete_package_pairs(assets):
    required = {'x86_64', 'aarch64_cortex-a53'}
    supported = required | {'aarch64_cortex-a73', 'aarch64_generic', 'mipsel_24kc', 'mips_24kc', 'arm_cortex-a9_vfpv3-d16'}
    actual = {(a['architecture'], a['format']) for a in assets}
    architectures = {arch for arch, _ in actual}
    complete = {(arch, fmt) for arch in architectures for fmt in ('apk', 'ipk')}
    return required <= architectures <= supported and actual == complete and len(assets) == len(actual)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--latest', action='store_true')
    parser.add_argument('--catalog-only', action='store_true')
    args = parser.parse_args()
    if args.catalog_only:
        write_catalog(args.destination)
        return
    source = args.source
    m = json.loads((source / 'openwrt-manifest.json').read_text())
    if m.get('edition', 'full') != 'full':
        raise ValueError('Use the paired Lite publisher for Xrust Lite releases')
    minimum_forkop_major = m.get('minimum_forkop_major', 2)
    if type(minimum_forkop_major) is not int or minimum_forkop_major not in (2, 3):
        raise ValueError('Unsupported minimum Forkop major in Xrust manifest')
    if minimum_forkop_major == 3 and args.latest:
        raise ValueError('Xrust for Forkop 3.x cannot replace the standalone 2.x latest pointer')
    version = m['version']
    if not re.fullmatch(r'\d+\.\d+\.\d+', version):
        raise ValueError('Invalid Xrust version')
    if (m.get('apk_signed') is not True or
            hashlib.sha256((source / 'forkop-apk.pem').read_bytes()).hexdigest() != m['signing_public_key_sha256']):
        raise ValueError('Unsigned APK release or signing key mismatch')
    if not complete_package_pairs(m['assets']):
        raise ValueError('Incomplete or unsupported Xrust package pairs')
    # Canary.2 accepts a cortex-a53 fallback on Beam; place the exact Beam
    # package first so existing installations select it before that fallback.
    m['assets'].sort(key=lambda a: (a['architecture'] != 'aarch64_cortex-a73', a['architecture'], a['format']))
    assets = []
    for a in m['assets']:
        revision = 'r1' if a['format'] == 'apk' else '1'
        if (a['package'] != 'rust-x' or a['version'] != version + '-' + revision or
                a['file'] != f'rust-x_{a["version"]}_{a["architecture"]}.{a["format"]}'):
            raise ValueError('Invalid Xrust package identity')
        p = source / a['file']
        if p.stat().st_size != a['size'] or hashlib.sha256(p.read_bytes()).hexdigest() != a['sha256']:
            raise ValueError(f'Size or checksum mismatch: {p.name}')
        if a['format'] == 'apk' and a.get('signed') is not True:
            raise ValueError(f'Unsigned APK: {p.name}')
        assets.append({**a, 'name': a['file'],
                       'url': f'https://mirror.51343.ru/forkop/rust-x/releases/{version}/{a["file"]}'})
    catalog = {**m, 'schema': 1, 'name': 'rust-x', 'package_revision': 1, 'assets': assets}
    target = args.destination / 'releases' / version
    if minimum_forkop_major == 3:
        publish_native_archive(source, target, catalog)
        print(f'Verified Rust X {version}: {len(assets)} packages')
        return
    target.mkdir(parents=True, exist_ok=True)
    for a in assets:
        p = target / a['name']
        if p.exists():
            if hashlib.sha256(p.read_bytes()).hexdigest() != a['sha256']:
                raise ValueError('Refusing to replace existing package')
        else:
            shutil.copyfile(source / a['name'], p)
    for name in ('openwrt-manifest.json', 'forkop-apk.pem', 'SHA256SUMS'):
        shutil.copyfile(source / name, target / name)
    atomic_json(target / 'manifest.json', catalog)
    write_catalog(args.destination)
    if args.latest:
        atomic_json(args.destination / 'latest.json', catalog)
    print(f'Verified Rust X {version}: {len(assets)} packages')


if __name__ == '__main__':
    main()
