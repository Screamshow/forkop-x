#!/usr/bin/env python3
"""Publish an exact signed Forkop X Lite and Xrust Lite pair on the mirror."""
import argparse
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import tempfile


def load_helper(filename, fallback=None):
    path = Path(__file__).with_name(filename)
    if not path.is_file() and fallback is not None:
        path = fallback
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


signer = load_helper('sign-forkop-release.py')
core_publisher = load_helper('publish-rust-x.py')
catalog_writer = load_helper('write-release-catalog.py',
                            Path(__file__).resolve().parents[1] / 'scripts/write-release-catalog.py')
UPDATES = '/forkop/lite/updates'


def verify_apks(directory, manifest, trusted_key, apk_tool):
    if (directory / 'forkop-apk.pem').read_bytes() != trusted_key:
        raise ValueError('Unexpected Lite APK signing public key')
    if (directory / 'SHA256SUMS').read_text() != signer.checksums(manifest):
        raise ValueError('Lite SHA256SUMS disagrees with the signed manifest')
    packages = []
    for asset in manifest['assets']:
        if asset['format'] == 'apk':
            package = directory / asset['file']
            signer.check_apk_identity(apk_tool, package, asset)
            packages.append(str(package.resolve()))
    with tempfile.TemporaryDirectory(prefix='forkop-lite-keys-') as temporary:
        (Path(temporary) / 'forkop-apk.pem').write_bytes(trusted_key)
        subprocess.run([apk_tool, '--keys-dir', temporary, 'verify', *packages], check=True)


def verify_signed_inputs(app, core, trusted_key, apk_tool):
    app_manifest = json.loads((app / 'forkop-manifest.json').read_text())
    core_manifest = json.loads((core / 'openwrt-manifest.json').read_text())
    signer.validate(app, app_manifest, signed=True, edition='lite')
    revision = signer.validate_lite_core(core, core_manifest, signed=True)
    if (app_manifest['xrust_version'] != core_manifest['version'] or
            app_manifest['xrust_revision'] != revision):
        raise ValueError('Forkop Lite and Xrust Lite pins disagree')
    verify_apks(app, app_manifest, trusted_key, apk_tool)
    verify_apks(core, core_manifest, trusted_key, apk_tool)
    return app_manifest, core_manifest, revision


def publish_signed_core(core, root, trusted_key, apk_tool):
    manifest = json.loads((core / 'openwrt-manifest.json').read_text())
    revision = signer.validate_lite_core(core, manifest, signed=True)
    verify_apks(core, manifest, trusted_key, apk_tool)
    core_publisher.publish_lite_archive(core, root / 'lite/rust-x', manifest, revision)
    print(f'Archived Xrust Lite {manifest["version"]}')


def make_release(manifest):
    version = manifest['version']
    canary = '-canary.' in version
    directory = f'canary/releases/{version}' if canary else f'releases/{version}'
    base = f'{UPDATES}/{directory}'
    release = dict(edition='lite', channel='canary' if canary else 'stable',
                   tag_name=version, html_url=base + '/',
                   xrust_version=manifest['xrust_version'], xrust_revision=manifest['xrust_revision'],
                   assets=[{'name': asset['file'], 'sha256': asset['sha256'],
                            'browser_download_url': f'{base}/{asset["file"]}'}
                           for asset in manifest['assets']])
    return directory, release


def version_key(version):
    match = catalog_writer.VERSION.fullmatch(version)
    if not match:
        raise ValueError('Invalid pointer version')
    return (*map(int, match.groups()[:3]), match[4] is None, int(match[4] or 0))


def archive_app(source, target, release):
    names = [asset['name'] for asset in release['assets']]
    names += ['forkop-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']

    if target.exists():
        if (target.is_symlink() or json.loads((target / 'release.json').read_text()) != release or
                any((target / name).is_symlink() or
                    (target / name).read_bytes() != (source / name).read_bytes() for name in names)):
            raise ValueError('Refusing to replace an immutable Forkop Lite archive')
        return

    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.forkop-lite-', dir=target.parent) as temporary:
        staged = Path(temporary) / target.name
        staged.mkdir(mode=0o755)
        for name in names:
            destination = staged / name
            shutil.copyfile(source / name, destination)
            destination.chmod(0o644)
        core_publisher.atomic_json(staged / 'release.json', release)
        staged.rename(target)


def publish_locked(app, core, root, verified):
    """Update the isolated Lite feed under its release catalog lock."""
    app_manifest, core_manifest, revision = verified
    updates = root / 'lite/updates'
    directory, release = make_release(app_manifest)
    pointer = updates / f'{release["channel"]}.json'
    if pointer.exists():
        current = json.loads(pointer.read_text())
        if (current.get('edition') != 'lite' or current.get('channel') != release['channel'] or
                version_key(current['tag_name']) > version_key(release['tag_name'])):
            raise ValueError('Refusing to replace an invalid or newer Forkop Lite channel pointer')

    core_publisher.publish_lite_archive(core, root / 'lite/rust-x', core_manifest, revision)
    archive_app(app, updates / directory, release)
    catalog = catalog_writer.build_catalog(updates, edition='lite')
    if not any(item['tag_name'] == release['tag_name'] for item in catalog['releases']):
        raise ValueError('New release failed to enter the verified Lite catalog')
    core_publisher.atomic_json(updates / 'releases.json', catalog)
    core_publisher.atomic_json(pointer, release)
    if release['channel'] == 'stable':
        core_publisher.atomic_json(updates / 'latest.json', release)
    print(f'Published Forkop X Lite {release["tag_name"]} with Xrust Lite {release["xrust_version"]}')


def main():
    import fcntl

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path, nargs='?')
    parser.add_argument('core', type=Path)
    parser.add_argument('--root', type=Path, default=Path('/srv/mirror/public/forkop'))
    parser.add_argument('--apk-tool', default='/root/.cache/forkop/openwrt-sdk/extracted/apk/staging_dir/host/bin/apk')
    parser.add_argument('--verify-only', action='store_true')
    args = parser.parse_args()
    trusted_key = (args.root / 'forkop-apk.pem').read_bytes()
    if args.app is None:
        if args.verify_only:
            parser.error('--verify-only requires the paired Forkop Lite directory')
        publish_signed_core(args.core, args.root, trusted_key, args.apk_tool)
        return
    verified = verify_signed_inputs(args.app, args.core, trusted_key, args.apk_tool)
    if args.verify_only:
        print(f'Verified signed Lite pair {verified[0]["version"]} / {verified[1]["version"]}')
        return
    updates = args.root / 'lite/updates'
    updates.mkdir(parents=True, exist_ok=True)
    with (updates / '.release-catalog.lock').open('w') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        publish_locked(args.app, args.core, args.root, verified)


if __name__ == '__main__':
    raise SystemExit('Lite publication has ended. Existing releases are read-only.')
