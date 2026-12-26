"""Write a local Tailscale Lite candidate for the two supported OpenWrt targets."""
import hashlib
import json
from pathlib import Path
import re
import sys


def manifest(directory, version):
    if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', version):
        raise ValueError('Invalid Tailscale version')
    assets = {}
    for machine, arch in [('aarch64', 'arm64'), ('x86_64', 'amd64')]:
        path = directory / f'tailscale-lite-linux-{arch}'
        if not path.is_file() or path.is_symlink() or not path.stat().st_size:
            raise ValueError(f'Invalid asset {path.name}')
        assets[machine] = {
            'url': f'https://mirror.51343.ru/forkop/support/tailscale-lite/{version}/{path.name}',
            'sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
            'size': path.stat().st_size,
        }
    return {'assets': assets, 'version': version}


if __name__ == '__main__':
    output = Path(sys.argv[1])
    data = manifest(output, sys.argv[2])
    (output / 'lite.json').write_text(json.dumps(data, indent=2) + '\n', encoding='utf-8')
