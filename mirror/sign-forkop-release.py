#!/usr/bin/env python3
"""Sign a complete Forkop release on the existing signing host."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile

PACKAGES = ('forkop', 'luci-app-forkop', 'luci-i18n-forkop-ru')
LITE_PACKAGES = ('forkop-lite', 'luci-app-forkop-lite', 'luci-i18n-forkop-lite-ru')
LITE_ARCHES = {'aarch64_cortex-a53', 'aarch64_cortex-a73', 'aarch64_generic'}
LITE_EXTENDED_ARCHES = LITE_ARCHES | {'x86_64', 'mipsel_24kc'}
LITE_ARMV7_ARCHES = LITE_EXTENDED_ARCHES | {'arm_cortex-a9_vfpv3-d16'}
LITE_MIPS_BE_ARCHES = LITE_ARMV7_ARCHES | {'mips_24kc'}


def apk_version(version):
    return version.replace('-canary.', '_rc')


def read_asset(directory, asset):
    name = asset['file']
    path = directory / name
    if path.is_symlink() or not path.is_file():
        raise ValueError(f'Invalid package path: {name}')
    data = path.read_bytes()
    if len(data) != asset['size'] or hashlib.sha256(data).hexdigest() != asset['sha256']:
        raise ValueError(f'Checksum mismatch: {name}')
    return data


def validate_ipk(data, package, version, architecture):
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as outer:
        controls = [m for m in outer.getmembers() if m.name.removeprefix('./') == 'control.tar.gz']
        if len(controls) != 1 or not controls[0].isfile():
            raise ValueError('Missing IPK control archive')
        with tarfile.open(fileobj=io.BytesIO(outer.extractfile(controls[0]).read()), mode='r:gz') as control:
            entries = [m for m in control.getmembers() if m.name.removeprefix('./') == 'control']
            if len(entries) != 1 or not entries[0].isfile():
                raise ValueError('Missing IPK control')
            fields = dict(line.split(': ', 1) for line in control.extractfile(entries[0]).read().decode().splitlines() if ': ' in line)
    if (fields.get('Package'), fields.get('Version'), fields.get('Architecture')) != (package, version, architecture):
        raise ValueError('IPK metadata mismatch')


def validate_signatures(directory, manifest):
    if manifest.get('apk_signed') is not True:
        raise ValueError('Unsigned manifest')
    if hashlib.sha256((directory / 'forkop-apk.pem').read_bytes()).hexdigest() != manifest['signing_public_key_sha256']:
        raise ValueError('Public key hash mismatch')
    for asset in manifest['assets']:
        if asset['format'] == 'apk' and asset.get('signed') is not True:
            raise ValueError('Unsigned APK')


def validate(directory, manifest, signed=False, edition='full'):
    if manifest.get('edition', 'full') != edition:
        raise ValueError('Forkop release edition mismatch')
    version = manifest['version']
    if not re.fullmatch(r'\d+\.\d+\.\d+(-canary\.\d+)?', version):
        raise ValueError('Invalid Forkop version')
    major = int(version.split('.', 1)[0])
    if edition == 'lite' and major < 3:
        raise ValueError('Forkop Lite requires version 3 or later')
    if major >= 3:
        xrust_version = manifest.get('xrust_version')
        if not isinstance(xrust_version, str) or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', xrust_version):
            raise ValueError('Expected an exact Xrust version')
    if not re.fullmatch(r'[0-9a-f]{40}', manifest['source_commit']):
        raise ValueError('Invalid source commit')
    if edition == 'lite':
        revision = manifest.get('xrust_revision')
        if type(revision) is not int or revision < 1:
            raise ValueError('Expected an exact Xrust Lite package revision')
    packages = LITE_PACKAGES if edition == 'lite' else PACKAGES
    expected = {f'{p}_{version}.{ext}' for p in packages for ext in ('apk', 'ipk')}
    assets = manifest['assets']
    if len(assets) != 6 or {a['file'] for a in assets} != expected:
        raise ValueError('Expected exactly six Forkop packages')
    for a in assets:
        name = a['file']
        package, ext = name.split('_', 1)[0], name.rsplit('.', 1)[1]
        if a['package'] != package or a['format'] != ext:
            raise ValueError('Unexpected package identity')
        expected_version = apk_version(version) if ext == 'apk' else version
        if a['version'] != expected_version or a['architecture'] != ('noarch' if ext == 'apk' else 'all'):
            raise ValueError('Unexpected package version/architecture')
        data = read_asset(directory, a)
        if ext == 'ipk':
            validate_ipk(data, package, expected_version, 'all')
        if signed and ext == 'apk' and a.get('signed') is not True:
            raise ValueError('Unsigned APK')
    if signed:
        validate_signatures(directory, manifest)


def validate_lite_core(directory, manifest, signed=False):
    version = manifest['version']
    if (manifest.get('edition') != 'lite' or manifest.get('minimum_forkop_major') != 3 or
            not re.fullmatch(r'\d+\.\d+\.\d+', version) or
            not re.fullmatch(r'[0-9a-f]{40}', manifest['binary_source_commit']) or
            not re.fullmatch(r'[0-9a-f]{64}', manifest['packaging_script_sha256'])):
        raise ValueError('Invalid Xrust Lite release metadata')
    assets = manifest['assets']
    architectures = {asset['architecture'] for asset in assets}
    expected = {(arch, fmt) for arch in architectures for fmt in ('apk', 'ipk')}
    # Preserve both historical package sets for rollback.
    if (architectures not in (LITE_ARCHES, LITE_EXTENDED_ARCHES, LITE_ARMV7_ARCHES, LITE_MIPS_BE_ARCHES) or len(assets) != len(expected) or
            {(asset['architecture'], asset['format']) for asset in assets} != expected):
        raise ValueError('Incomplete or unsupported Xrust Lite package set')

    revisions = set()
    for asset in assets:
        arch, fmt = asset['architecture'], asset['format']
        prefix = 'r' if fmt == 'apk' else ''
        revision = re.fullmatch(re.escape(version) + rf'-{prefix}([1-9][0-9]*)', asset['version'])
        if (not revision or asset['package'] != 'rust-x-lite' or
                asset['file'] != f'rust-x-lite_{asset["version"]}_{arch}.{fmt}'):
            raise ValueError('Invalid Xrust Lite package identity')
        if type(asset.get('installed_size')) is not int or asset['installed_size'] <= 0:
            raise ValueError('Invalid Xrust Lite package installed size')
        revisions.add(int(revision[1]))
        data = read_asset(directory, asset)
        if fmt == 'ipk':
            validate_ipk(data, 'rust-x-lite', asset['version'], arch)
    if len(revisions) != 1:
        raise ValueError('Mixed Xrust Lite package revisions')
    if signed:
        validate_signatures(directory, manifest)
    return revisions.pop()


def check_apk_identity(apk_tool, package, asset):
    dump = subprocess.check_output([apk_tool, 'adbdump', '--allow-untrusted', str(package)], text=True)
    for field, value in (('name', asset['package']), ('version', asset['version']), ('arch', asset['architecture'])):
        if not re.search(r'^  ' + field + ': ' + re.escape(value) + '$', dump, re.MULTILINE):
            raise ValueError('APK metadata mismatch')


def unsigned_identity(manifest):
    result = {name: value for name, value in manifest.items()
              if name not in ('apk_signed', 'signing_public_key_sha256', 'assets')}
    assets = []
    for asset in sorted(manifest['assets'], key=lambda value: value['file']):
        asset = dict(asset)
        if asset['format'] == 'apk':
            asset['sha256'] = asset.pop('unsigned_sha256', asset['sha256'])
            asset.pop('size')
            asset.pop('signed', None)
        assets.append(asset)
    return dict(result, assets=assets)


def checksums(manifest):
    return ''.join(f'{asset["sha256"]}  {asset["file"]}\n' for asset in manifest['assets'])


def use_archived_signatures(directory, path, manifest, archive, core, apk_tool, public_key):
    if archive.is_symlink() or not archive.is_dir():
        raise ValueError('Invalid archive directory for Lite signing reuse')
    archived = json.loads((archive / path.name).read_text())
    if unsigned_identity(archived) != unsigned_identity(manifest):
        raise ValueError('Unsigned Lite build does not match the immutable signed archive')
    if core:
        validate_lite_core(archive, archived, signed=True)
    else:
        validate(archive, archived, signed=True, edition='lite')
    if (archive / 'forkop-apk.pem').read_bytes() != public_key.read_bytes():
        raise ValueError('Archived Lite signing key does not match the trusted key')
    if (archive / 'SHA256SUMS').read_text() != checksums(archived):
        raise ValueError('Lite SHA256SUMS disagrees with the signed manifest')
    with tempfile.TemporaryDirectory(prefix='forkop-trusted-keys-') as temporary:
        shutil.copyfile(public_key, Path(temporary) / 'forkop-apk.pem')
        for asset in archived['assets']:
            if asset['format'] == 'apk':
                package = (archive / asset['file']).resolve()
                check_apk_identity(apk_tool, package, asset)
                subprocess.run([apk_tool, '--keys-dir', temporary, 'verify', str(package)], check=True)
    for asset in archived['assets']:
        shutil.copyfile(archive / asset['file'], directory / asset['file'])
    for name in (path.name, 'forkop-apk.pem', 'SHA256SUMS'):
        shutil.copyfile(archive / name, directory / name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--edition', choices=('full', 'lite'), default='full')
    parser.add_argument('--project', choices=('forkop', 'rust-x'), default='forkop')
    parser.add_argument('--reuse-signed-from', type=Path,
                        help='Reuse verified APK signatures from an existing immutable Lite archive')
    parser.add_argument('--apk-tool', required=True)
    parser.add_argument('--sign-key', required=True)
    parser.add_argument('--public-key', type=Path, required=True)
    args = parser.parse_args()
    if args.project == 'rust-x' and args.edition != 'lite':
        parser.error('Use the Xrust signer for the full edition')
    if args.reuse_signed_from is not None and args.edition != 'lite':
        parser.error('--reuse-signed-from requires --edition lite')
    core = args.project == 'rust-x'
    path = args.directory / ('openwrt-manifest.json' if core else 'forkop-manifest.json')
    manifest = json.loads(path.read_text())

    def validate_manifest(signed=False):
        if core:
            validate_lite_core(args.directory, manifest, signed=signed)
        else:
            validate(args.directory, manifest, signed=signed, edition=args.edition)

    validate_manifest()
    if args.reuse_signed_from is not None and (args.reuse_signed_from.exists() or args.reuse_signed_from.is_symlink()):
        use_archived_signatures(args.directory, path, manifest, args.reuse_signed_from,
                                core, args.apk_tool, args.public_key)
        return
    with tempfile.TemporaryDirectory(prefix='forkop-trusted-keys-') as temporary:
        shutil.copyfile(args.public_key, Path(temporary) / 'forkop-apk.pem')
        for asset in manifest['assets']:
            if asset['format'] != 'apk':
                continue
            package = str((args.directory / asset['file']).resolve())
            check_apk_identity(args.apk_tool, package, asset)
            # Reusing a signed staging directory must not add a second signature.
            verified = subprocess.run([args.apk_tool, '--keys-dir', temporary, 'verify', package], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if verified.returncode:
                subprocess.run([args.apk_tool, 'adbsign', '--allow-untrusted', '--sign-key', args.sign_key, package], check=True)
            subprocess.run([args.apk_tool, '--keys-dir', temporary, 'verify', package], check=True)
            asset.setdefault('unsigned_sha256', asset['sha256'])
            asset['sha256'] = hashlib.sha256(Path(package).read_bytes()).hexdigest()
            asset['size'] = Path(package).stat().st_size
            asset['signed'] = True
    manifest['apk_signed'] = True
    manifest['signing_public_key_sha256'] = hashlib.sha256(args.public_key.read_bytes()).hexdigest()
    shutil.copyfile(args.public_key, args.directory / 'forkop-apk.pem')
    validate_manifest(signed=True)
    path.write_text(json.dumps(manifest, indent=2) + '\n')
    (args.directory / 'SHA256SUMS').write_text(checksums(manifest))


if __name__ == '__main__':
    main()
