"""Prepare immutable OpenWrt Full sources and mirror metadata locally. No upload."""
import argparse
import hashlib
import json
import re
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

import release


def catalog(html, sums):
    return release.openwrt_source_catalog(html, sums)[0]


def update(html, sums, version, checksum):
    old = catalog(html, sums)
    top = next(iter(old.versions))
    if (not release.OPENWRT_SOURCE_VERSION.fullmatch(version)
            or release.version_key(version) <= release.version_key(top)):
        raise ValueError('Expected a new stable version')
    name = release.openwrt_source_name(version)
    option = f'<option value="{old.download}">{top}</option>'
    link = f'<a id="download" href="{old.download}"'
    if html.count(option) != 1 or html.count(link) != 1:
        raise ValueError('Unexpected source page template')
    html = html.replace(option, f'<option value="{name}">{version}</option>\n' + option)
    html = html.replace(link, f'<a id="download" href="{name}"')
    sums = sums.rstrip(b'\n') + f'\n{checksum}  {name}\n'.encode()
    if catalog(html, sums).versions != {version: name, **old.versions}:
        raise ValueError('Unexpected change to source history')
    return html.encode(), sums


def prepare(base, out, version, archive, review, commit, packaging_sha256):
    lines = review.read_text(encoding='utf-8').splitlines()
    notice = review.with_suffix('.README.md').read_bytes()
    if lines[:2] != [commit, 'README.md sha256=' + hashlib.sha256(notice).hexdigest()]:
        raise ValueError('Source review does not match manifest or README')
    with tarfile.open(archive, 'r:gz') as tar:
        if (tar.getnames() != lines[2:] + ['README.md', 'vendor/blake3/c']
                or not all(m.isfile() for m in tar.getmembers()[:-1])
                or not tar.getmembers()[-1].isdir()
                or tar.extractfile('README.md').read() != notice):
            raise ValueError('Unexpected source archive contents')
        packaging = tar.extractfile('scripts/package_openwrt.py').read()
        if hashlib.sha256(packaging).hexdigest() != packaging_sha256:
            raise ValueError('Packaging script does not match the binary build')
    checksum = release.digest(archive)
    html, sums = update((base / 'index.html').read_bytes().decode(),
                        (base / 'SHA256SUMS').read_bytes(), version, checksum)
    out.mkdir()
    for name, data in [(release.openwrt_source_name(version), archive.read_bytes()),
                       ('SHA256SUMS', sums), ('index.html', html)]:
        with (out / name).open('xb') as f:
            f.write(data)
    print('Local only:', out, version, commit, checksum)


def identity(manifest):
    version = manifest['version']
    if (manifest.get('name', 'rust-x') != 'rust-x' or manifest.get('edition', 'full') != 'full'
            or not manifest.get('assets') or any(a.get('package') != 'rust-x' for a in manifest['assets'])
            or not re.fullmatch('[0-9a-f]{40}', manifest['binary_source_commit'])
            or not release.OPENWRT_SOURCE_VERSION.fullmatch(version)):
        raise ValueError('Expected the Xrust OpenWrt stable manifest')
    return version, manifest['binary_source_commit']


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('snapshot', type=Path, help='Current index.html and SHA256SUMS')
    parser.add_argument('output', type=Path, help='New directory')
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_bytes())
    version, commit = identity(manifest)
    scripts = release.XRUST_FINALIZE.parent
    review = scripts / 'openwrt-sources' / (version + '.txt')
    with tempfile.TemporaryDirectory() as work:
        archive = Path(work) / release.openwrt_source_name(version)
        subprocess.run([sys.executable, '-B', str(scripts / 'export_openwrt_full.py'),
                        version, str(archive)], check=True)
        prepare(args.snapshot, args.output, version, archive, review, commit, manifest['packaging_script_sha256'])


if __name__ == '__main__':
    main()
