#!/usr/bin/env python3
"""Build, sign, publish and verify Forkop X and/or Xrust in one command.

Run on the operator computer with gh authentication and mirror SSH access.
Private signing and SSH keys never enter GitHub Actions.
"""
import argparse
import base64
import hashlib
from html.parser import HTMLParser
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
XRUST_FINALIZE = ROOT / 'artifacts/xrust/scripts/finalize_release.py'
HOST = 'root@192.168.200.138'
APK = '/root/.cache/forkop/openwrt-sdk/extracted/apk/staging_dir/host/bin/apk'
KEY = '/srv/mirror/keys/forkop-apk.pem'
PUBLIC_KEY = '/srv/mirror/public/forkop/forkop-apk.pem'
DEFAULT_SSH = Path(os.environ.get('FORKOP_SSH_KEY') or Path.home() / '.ssh/forkop_mirror')
BASE = 'https://mirror.51343.ru'
LITE_BASE = BASE + '/forkop/lite'
LITE_ROOT = '/srv/mirror/public/forkop/lite'
GITHUB_DISPATCH_API_VERSION = '2026-03-10'


def run(*args, capture=False):
    if capture:
        return subprocess.check_output([str(a) for a in args], text=True, encoding='utf-8').strip()
    subprocess.run([str(a) for a in args], check=True)


def gh(*args):
    return json.loads(run('gh', *args, capture=True))


def load(path):
    spec = importlib.util.spec_from_file_location(path.stem, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def fetch(url):
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read()


def public_json(url):
    return json.loads(fetch(url))


def verify_mirror_asset(url, size, sha256):
    hasher = hashlib.sha256()
    remaining = size
    with urllib.request.urlopen(url, timeout=60) as response:
        while chunk := response.read(min(1024 * 1024, remaining + 1)):
            remaining -= len(chunk)
            if remaining < 0:
                break
            hasher.update(chunk)
    if remaining != 0 or hasher.hexdigest() != sha256:
        raise ValueError(f'Mirror package size or checksum mismatch: {url.rsplit("/", 1)[-1]}')


OPENWRT_SOURCE_73 = 'xrust-openwrt-0.0.73-source-r2.tar.gz'
# The selector offers the README supplement while the original stays immutable.
OPENWRT_SOURCE_73_HASHES = {
    'xrust-openwrt-0.0.73.tar.gz': 'a6c621a547daaefe9b664112d9dfeb21655c80c756032d40f39ecf6ce6091a1a',
    OPENWRT_SOURCE_73: '814c9f256abccac7059de5ff3eb413d0077c65ed0de203bc7fb538353410ce66',
}
OPENWRT_SOURCE_VERSION = re.compile(r'(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}')


def openwrt_source_name(version):
    return OPENWRT_SOURCE_73 if version == '0.0.73' else f'xrust-openwrt-{version}.tar.gz'


class OpenWrtSourceIndex(HTMLParser):
    """Read the archive selector and its default download link."""

    VOID_TAGS = {'area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input',
                 'link', 'meta', 'param', 'source', 'track', 'wbr'}

    def __init__(self):
        super().__init__()
        self.stack = []
        self.controls = set()
        self.versions = {}
        self.download = None
        self.option = None

    def handle_starttag(self, tag, raw_attrs):
        attrs = dict(raw_attrs)
        control = attrs.get('id')
        suppressed = (
            (bool(self.stack) and self.stack[-1][2])
            or tag in {'head', 'template', 'noscript', 'script', 'style', 'iframe', 'textarea', 'title'}
            or (tag in {'details', 'dialog'} and 'open' not in attrs)
            or (tag == 'fieldset' and 'disabled' in attrs)
            or 'hidden' in attrs or 'inert' in attrs
            or (attrs.get('aria-hidden') or '').lower() == 'true'
            or re.search(r'(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\b',
                         attrs.get('style') or '', re.IGNORECASE)
        )
        if tag == 'base' and 'href' in attrs:
            raise ValueError('OpenWrt source index changes the archive URL base')
        if any(name == 'id' and value in {'version', 'download'} for name, value in raw_attrs):
            expected_tag = 'select' if control == 'version' else 'a'
            if (len(raw_attrs) != len(attrs) or control in self.controls or
                    tag != expected_tag or suppressed or 'disabled' in attrs):
                raise ValueError('Invalid OpenWrt source index control')
            self.controls.add(control)
            if control == 'download':
                self.download = attrs.get('href')
        if tag == 'option' and self.stack and self.stack[-1][:2] == ('select', 'version'):
            if len(raw_attrs) != len(attrs) or suppressed or 'disabled' in attrs:
                raise ValueError('Invalid OpenWrt source index option')
            self.option = (attrs.get('value'), attrs.get('label'), 'selected' in attrs, [])
        elif self.option is not None:
            raise ValueError('Invalid markup in OpenWrt source index option')
        if tag not in self.VOID_TAGS:
            self.stack.append((tag, control, suppressed))

    def handle_startendtag(self, tag, attrs):
        self.handle_starttag(tag, attrs)
        if tag not in self.VOID_TAGS:
            self.handle_endtag(tag)

    def handle_data(self, data):
        if self.option is not None:
            self.option[3].append(data)

    def handle_endtag(self, tag):
        if not self.stack or self.stack.pop()[0] != tag:
            raise ValueError('Invalid OpenWrt source index markup')
        if tag == 'option' and self.option is not None:
            name, label, selected, text = self.option
            self.option = None
            version = ''.join(text).strip()
            if (not OPENWRT_SOURCE_VERSION.fullmatch(version) or version in self.versions or
                    name != openwrt_source_name(version) or (label is not None and label.strip() != version) or
                    (selected and self.versions)):
                raise ValueError('Invalid OpenWrt source index version')
            self.versions[version] = name

    def verify(self, version):
        if self.stack or not self.versions or version not in self.versions:
            raise ValueError('OpenWrt source index version missing or malformed')
        top = next(iter(self.versions))
        if version_key(top) != max(map(version_key, self.versions)) or self.download != self.versions[top]:
            raise ValueError('OpenWrt source index default download does not match the newest version')


def openwrt_source_checksums(data):
    checksums = {}
    for line in data.splitlines():
        match = re.fullmatch(rb'([0-9a-f]{64})  ([A-Za-z0-9_.-]+)', line)
        if not match:
            raise ValueError('Malformed OpenWrt source checksum')
        checksum, name = (part.decode('ascii') for part in match.groups())
        if name in checksums:
            raise ValueError(f'Duplicate OpenWrt source checksum: {name}')
        checksums[name] = checksum
    return checksums


def openwrt_source_catalog(html, sums, version='0.0.73'):
    """Apply the same history checks to local staging and the public mirror."""
    index = OpenWrtSourceIndex()
    index.feed(html)
    index.close()
    index.verify(version)
    checksums = openwrt_source_checksums(sums)
    if not {f'0.0.{i}' for i in range(1, 74)} <= index.versions.keys():
        raise ValueError('OpenWrt source index missing historical versions')
    if (set(checksums) != set(index.versions.values()) | set(OPENWRT_SOURCE_73_HASHES)
            or not OPENWRT_SOURCE_73_HASHES.items() <= checksums.items()):
        raise ValueError('OpenWrt source checksum missing or incorrect for catalog history')
    return index, checksums


def verify_openwrt_source(version, commit):
    """Require the reviewed Full archive on the public mirror before signing."""
    if not OPENWRT_SOURCE_VERSION.fullmatch(version):
        raise ValueError("Invalid OpenWrt source version")
    exporter = XRUST_FINALIZE.with_name("export_openwrt_full.py")
    review = exporter.parent / "openwrt-sources" / (version + ".txt")
    lines = review.read_text(encoding="utf-8").splitlines()
    if lines[:1] != [commit]:
        raise ValueError("Full source review does not match the binary commit")
    if version_key(version) > version_key('0.0.73') and (
            len(lines) < 2 or lines[1] != 'README.md sha256=' + digest(review.with_suffix('.README.md'))):
        raise ValueError('Missing or changed reviewed OpenWrt source README')
    name = f"xrust-openwrt-{version}.tar.gz"
    base = BASE + "/forkop/rust-x/sources/"
    _, checksums = openwrt_source_catalog(fetch(base).decode("utf-8"), fetch(base + "SHA256SUMS"), version)
    with tempfile.TemporaryDirectory() as work:
        archive = Path(work) / name
        subprocess.run([sys.executable, "-B", str(exporter), version, str(archive)], check=True)
        expected = OPENWRT_SOURCE_73_HASHES if version == '0.0.73' else {name: digest(archive)}
        if any(checksums.get(filename) != sha256 for filename, sha256 in expected.items()):
            raise ValueError("OpenWrt source checksum missing or incorrect")
        if fetch(base + name) != archive.read_bytes():
            raise ValueError("OpenWrt source archive mismatch")
        if version == '0.0.73':
            if (digest(archive) != expected[name] or
                    hashlib.sha256(fetch(base + OPENWRT_SOURCE_73)).hexdigest() != expected[OPENWRT_SOURCE_73]):
                raise ValueError("OpenWrt 0.0.73 source archive mismatch")


def verify_xrust_pin(version, expected_revision=None):
    """Require the immutable mirror archive to match the public Xrust release."""
    tag = f'rust-x-v{version}'
    release = gh('api', f'repos/Screamshow/xrust/releases/tags/{tag}')
    if release.get('draft') or release.get('prerelease') or release.get('tag_name') != tag:
        raise ValueError(f'Pinned Xrust {version} must be a public stable release')
    base = BASE + f'/forkop/rust-x/releases/{version}/'
    manifest = public_json(base + 'manifest.json')
    revision = manifest.get('package_revision')
    if (manifest.get('schema') != 1 or manifest.get('name') != 'rust-x' or manifest.get('apk_signed') is not True or
            manifest.get('version') != version or manifest.get('minimum_forkop_major') != 3 or
            type(revision) is not int or revision <= 0 or
            (expected_revision is not None and revision != expected_revision)):
        raise ValueError(f'Invalid mirror manifest for pinned Xrust {version}')

    github_packages = {asset['name']: asset for asset in release['assets']
                       if re.fullmatch(r'rust-x_[A-Za-z0-9_.+-]+\.(apk|ipk)', asset['name'])}
    if not load(ROOT / 'mirror/publish-rust-x.py').complete_package_pairs(manifest['assets']):
        raise ValueError(f'Incomplete mirror archive for pinned Xrust {version}')
    seen = set()
    for asset in manifest['assets']:
        name, fmt, arch = asset['name'], asset['format'], asset['architecture']
        package_version = version + (f'-r{revision}' if fmt == 'apk' else f'-{revision}')
        upstream = github_packages.get(name, {})
        if (name in seen or asset['package'] != 'rust-x' or asset.get('file', name) != name or
                name != f'rust-x_{package_version}_{arch}.{fmt}' or asset['version'] != package_version or
                asset['url'] != base + name or type(asset['size']) is not int or asset['size'] <= 0 or
                not re.fullmatch(r'[a-f0-9]{64}', asset['sha256']) or
                upstream.get('size') != asset['size'] or upstream.get('digest') != 'sha256:' + asset['sha256']):
            raise ValueError(f'Pinned Xrust GitHub/mirror asset mismatch: {name}')
        seen.add(name)
    if seen != set(github_packages):
        raise ValueError(f'Incomplete mirror archive for pinned Xrust {version}')
    for asset in manifest['assets']:
        verify_mirror_asset(asset['url'], asset['size'], asset['sha256'])


def version_key(version):
    match = re.fullmatch(r'(\d+)\.(\d+)\.(\d+)(?:-canary\.(\d+))?', version)
    if not match:
        raise ValueError('Invalid catalog version')
    return (*map(int, match.groups()[:3]), match[4] is None, int(match[4] or 0))


def release_source_ref(value):
    if not value.get('draft'):
        return value['tag_name']
    ref = value.get('target_commitish', '')
    if not re.fullmatch(r'[0-9a-f]{40}', ref):
        raise ValueError('Draft release must pin its exact source commit')
    return ref


def verify_uploaded(release, directory, names):
    assets = {a['name']: a for a in release['assets']}
    for name in names:
        path = directory / name
        asset = assets.get(name, {})
        if asset.get('size') != path.stat().st_size or asset.get('digest') != 'sha256:' + digest(path):
            raise ValueError(f'GitHub asset mismatch: {name}')


class BuildFailed(RuntimeError):
    """A workflow finished with an unsuccessful conclusion."""


def wait_run(repo, run_id, source, timeout):
    deadline = time.monotonic() + timeout
    previous = None
    while time.monotonic() < deadline:
        state = gh('run', 'view', str(run_id), '-R', repo, '--json', 'status,conclusion,headSha')
        if state['headSha'] != source:
            raise ValueError('Build source changed; refusing to publish')
        if state['status'] != previous:
            print(f'{repo} build {run_id}: {state["status"]}', flush=True)
            previous = state['status']
        if state['status'] == 'completed':
            if state['conclusion'] != 'success':
                raise BuildFailed(f'Build failed: {state["conclusion"]}')
            return
        time.sleep(10)
    raise TimeoutError(f'Build {run_id} timed out; resume using --resume')


def wait_mirror(url, expected, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        data = public_json(url)
        if data.get('tag_name', data.get('version')) == expected:
            return data
        time.sleep(10)
    raise TimeoutError('Mirror did not select the requested release')


class Release:
    def __init__(self, args, project, version):
        self.args, self.project, self.version = args, project, version
        self.xrust_version = args.xrust_version if project == 'forkop' else None
        self.xrust_revision = None
        forkop_version = getattr(args, 'forkop', None)
        self.archive_only = project == 'rust-x' and bool(forkop_version and version_key(forkop_version)[0] >= 3)
        self.repo = 'Screamshow/' + ('forkop-x' if project == 'forkop' else 'xrust')
        self.tag = version if project == 'forkop' else 'rust-x-v' + version
        self.directory = (args.output / project / self.tag).resolve()
        self.build_record = self.directory / '.workflow-run.json'
        self.workflow = 'build.yml' if project == 'forkop' else 'release.yml'
        self.ssh = ['ssh', '-i', str(args.ssh_key), '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', HOST]
        self.scp = ['scp', '-i', str(args.ssh_key), '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10']

    def remote(self, command):
        return run(*self.ssh, command, capture=True)

    def saved_build(self):
        if not self.args.resume or not self.build_record.is_file():
            return None
        record = json.loads(self.build_record.read_text(encoding='utf-8'))
        run_id = record.get('run_id')
        pending_tag_push = run_id is None and record.get('pending_tag_push') is True
        if (record.get('repo') != self.repo or record.get('tag') != self.tag or
                not re.fullmatch(r'[0-9a-f]{40}', record.get('source', '')) or
                (not pending_tag_push and (type(run_id) is not int or run_id <= 0))):
            raise ValueError('Invalid local workflow run record for this release')
        return record

    def save_build(self, run_id, *, pending_tag_push=False):
        if not pending_tag_push and (type(run_id) is not int or run_id <= 0):
            raise ValueError('GitHub dispatch did not return a workflow run ID')
        self.directory.mkdir(parents=True, exist_ok=True)
        descriptor, path = tempfile.mkstemp(dir=self.directory, prefix='.workflow-run-')
        path = Path(path)
        try:
            with os.fdopen(descriptor, 'w', encoding='utf-8') as file:
                json.dump(dict(repo=self.repo, tag=self.tag, source=self.source, run_id=run_id,
                               pending_tag_push=pending_tag_push), file)
            path.replace(self.build_record)
        finally:
            path.unlink(missing_ok=True)

    def exact_tag_exists(self):
        tag_ref = 'refs/tags/' + self.tag
        refs = gh('api', f'repos/{self.repo}/git/matching-refs/tags/{self.tag}')
        if not any(item['ref'] == tag_ref for item in refs):
            return False
        if gh('api', f'repos/{self.repo}/commits/{self.tag}')['sha'] != self.source:
            raise ValueError('Existing release tag points to a different commit')
        return True

    def preflight(self):
        releases = gh('api', '--paginate', f'repos/{self.repo}/releases', '--slurp')
        found = [r for page in releases for r in page if r['tag_name'] == self.tag]
        self.existing = found[0] if found else None
        if self.existing and not self.args.resume:
            raise ValueError(f'{self.tag} already exists; use --resume to continue verification/sync')
        saved = self.saved_build() if not self.existing or self.existing['draft'] else None
        needs_xrust_pin = self.project == 'forkop' and version_key(self.version)[0] >= 3
        if needs_xrust_pin and not self.existing and not saved and self.xrust_version is None:
            raise ValueError('A new Forkop 3.x release requires --xrust-version')
        if self.existing:
            # A draft created by workflow_dispatch may not create its tag until
            # publication. Resume from its pinned build commit in that case.
            draft_target = self.existing.get('target_commitish') or ''
            if (self.project == 'rust-x' and self.existing['draft'] and
                    not re.fullmatch(r'[0-9a-f]{40}', draft_target)):
                # Xrust's tag-triggered workflow can leave target_commitish as
                # "main" in the draft, even though the tag already exists.
                refs = gh('api', f'repos/{self.repo}/git/matching-refs/tags/{self.tag}')
                tag_ref = 'refs/tags/' + self.tag
                if not any(item['ref'] == tag_ref for item in refs):
                    raise ValueError('Draft release must pin its exact source commit')
                ref = tag_ref
            else:
                ref = release_source_ref(self.existing)
            self.source = gh('api', f'repos/{self.repo}/commits/{ref}')['sha']
            if saved and saved['source'] != self.source:
                raise ValueError('Draft source differs from the local workflow run record')
        else:
            self.source = saved['source'] if saved else gh('api', f'repos/{self.repo}/commits/main')['sha']
        if needs_xrust_pin and (not self.existing or self.existing['draft']):
            self.read_xrust_source_pin()
        if self.project == 'rust-x' and not self.existing:
            content = gh('api', f'repos/{self.repo}/contents/Cargo.toml?ref={self.source}')
            cargo = base64.b64decode(content['content']).decode()
            workspace = cargo.split('[workspace.package]', 1)[1].split('\n[', 1)[0]
            if not re.search(r'^version = "' + re.escape(self.version) + r'"$', workspace, re.MULTILINE):
                raise ValueError('Prepare and push the Xrust workspace version/notes before releasing')
        if not self.existing or self.existing['draft']:
            self.exact_tag_exists()
        channel = ('canary' if '-canary.' in self.version else 'stable')
        pointer = BASE + ('/forkop/rust-x/latest.json' if self.project == 'rust-x' else f'/forkop/updates/{channel}.json')
        if not self.archive_only:
            current = public_json(pointer)
            if version_key(current.get('version', current.get('tag_name'))) > version_key(self.version):
                raise ValueError('Requested release is older than the mirror channel; refusing to move it backward')
        self.remote(f'test -x {APK} && test -r {KEY} && test -r {PUBLIC_KEY}')
        if self.project == 'forkop' and version_key(self.version)[0] >= 3:
            publisher = 'sync-forkop-canary' if channel == 'canary' else 'publish-forkop-feed'
            self.remote('test -r /usr/local/lib/forkop/write-channel-manifest.sh && '
                        f'grep -Fq write-channel-manifest.sh /usr/local/sbin/{publisher} && '
                        'grep -Fq xrust_version /usr/local/lib/forkop/write-release-catalog.py')

    def read_xrust_source_pin(self):
        contents = f'repos/{self.repo}/contents/forkop'
        if self.existing and self.existing['draft']:
            files = gh('api', f'{contents}?ref={self.source}')
            if not any(item['name'] == 'xrust-pin' for item in files):
                if self.xrust_version is None:
                    raise ValueError('Resume this legacy Forkop draft with its exact --xrust-version')
                return
        info = gh('api', f'{contents}/xrust-pin?ref={self.source}')
        pin = re.fullmatch(r'([0-9]+\.[0-9]+\.[0-9]+) ([1-9][0-9]*)\n?',
                           base64.b64decode(info['content']).decode())
        if pin is None or (self.xrust_version is not None and pin[1] != self.xrust_version):
            raise ValueError('The requested Xrust release does not match forkop/xrust-pin at the build source')
        self.xrust_version, self.xrust_revision = pin[1], int(pin[2])

    def draft_has_build_assets(self, release):
        if not release['isDraft']:
            return True
        uploaded = {a['name']: a for a in release['assets']
                    if a.get('size', 0) > 0 and a.get('state', 'uploaded').lower() == 'uploaded'}
        if self.project == 'forkop':
            packages = load(ROOT / 'mirror/sign-forkop-release.py').PACKAGES
            return all(f'{package}_{self.version}.{ext}' in uploaded
                       for package in packages for ext in ('apk', 'ipk'))
        recovery = ('Inconsistent Xrust draft. Stop automatic rebuilds and inspect the draft ID, tag and '
                    'checksums against the saved signing output before restoring any interrupted uploads.')
        if 'forkop-apk.pem' in uploaded and 'openwrt-manifest.json' not in uploaded:
            raise ValueError(recovery)
        if any(a['name'].startswith('xrust-stage-') for a in release['assets']):
            return False
        if 'openwrt-manifest.json' not in uploaded:
            if release['assets']:
                draft = gh('api', f'repos/{self.repo}/releases/{release["databaseId"]}')
                if (not draft['draft'] or draft['tag_name'] != self.tag or
                        any(a['uploader']['login'] != 'github-actions[bot]' for a in draft['assets'])):
                    raise ValueError(recovery)
            return False
        manifest = json.loads(run('gh', 'release', 'download', self.tag, '-R', self.repo,
                                  '-p', 'openwrt-manifest.json', '-O', '-', capture=True))
        if manifest.get('version') != self.version or manifest.get('binary_source_commit') != self.source:
            raise ValueError('Xrust draft manifest does not match the release source or version')
        assets = manifest.get('assets', [])
        pairs = {(a['architecture'], a['format']) for a in assets}
        architectures = {arch for arch, _ in pairs}
        if (not {'x86_64', 'aarch64_cortex-a53'} <= architectures or len(pairs) != len(assets) or
                pairs != {(arch, fmt) for arch in architectures for fmt in ('apk', 'ipk')}):
            raise ValueError(recovery)
        if bool(manifest.get('apk_signed')) != ('forkop-apk.pem' in uploaded) or not all(
            a['file'] in uploaded and uploaded[a['file']]['size'] == a['size'] and
            uploaded[a['file']].get('digest') == 'sha256:' + a['sha256'] for a in assets):
            raise ValueError(recovery)
        return True

    def tag_push_run(self, *, create):
        if create:
            self.save_build(None, pending_tag_push=True)
            run('gh', 'api', f'repos/{self.repo}/git/refs', '-f', 'ref=refs/tags/' + self.tag, '-f', 'sha=' + self.source)
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            runs = gh('run', 'list', '-R', self.repo, '--workflow', self.workflow, '--event', 'push',
                      '--commit', self.source, '--limit', '30',
                      '--json', 'databaseId,headSha,headBranch')
            matches = [r for r in runs if r['headSha'] == self.source and r['headBranch'] == self.tag]
            if len(matches) > 1:
                raise RuntimeError('Multiple exact tag builds appeared; inspect GitHub Actions before resuming')
            if matches:
                return matches[0]['databaseId']
            time.sleep(5)
        raise TimeoutError('No release build appeared; inspect GitHub Actions before retrying')

    def dispatch_build(self, *, pending_tag_push=False):
        if self.exact_tag_exists():
            if pending_tag_push:
                return self.tag_push_run(create=False)
            ref = self.tag
        elif self.project == 'rust-x' or gh('api', f'repos/{self.repo}/commits/main')['sha'] != self.source:
            # A new Xrust tag starts its only build. For an old Forkop draft,
            # a tag also lets recovery use its exact commit after main advances.
            return self.tag_push_run(create=True)
        else:
            ref = 'main'
        inputs = ['-f', 'inputs[tag]=' + self.tag] if self.project == 'rust-x' else [
            '-f', 'inputs[release_tag]=' + self.tag, '-F', 'inputs[publish_release]=true']
        dispatched = gh('api', f'repos/{self.repo}/actions/workflows/{self.workflow}/dispatches',
                        '-H', 'X-GitHub-Api-Version: ' + GITHUB_DISPATCH_API_VERSION,
                        '-f', 'ref=' + ref, *inputs)
        return dispatched.get('workflow_run_id')

    def build(self):
        if self.existing and (not self.existing['draft'] or self.draft_has_build_assets(self.current())):
            return
        saved = self.saved_build()
        if saved and saved['run_id'] is not None:
            run_id = saved['run_id']
            state = gh('run', 'view', str(run_id), '-R', self.repo, '--json', 'status,headSha')
            if state['headSha'] != self.source:
                raise ValueError('Saved workflow run does not match the release source')
            if state['status'] != 'completed':
                wait_run(self.repo, run_id, self.source, self.args.timeout)
                if self.draft_has_build_assets(self.current()):
                    return
        run_id = self.dispatch_build(pending_tag_push=bool(saved and saved.get('pending_tag_push')))
        self.save_build(run_id)
        wait_run(self.repo, run_id, self.source, self.args.timeout)
        if not self.draft_has_build_assets(self.current()):
            raise RuntimeError('The release draft is still missing build assets; resume using --resume')

    def current(self):
        return gh('release', 'view', self.tag, '-R', self.repo, '--json', 'isDraft,databaseId,assets')

    def finalize_forkop(self):
        release = self.current()
        if not release['isDraft']:
            raise ValueError('Refusing to replace a public Forkop release')
        value = gh('api', f'repos/{self.repo}/releases/{release["databaseId"]}')
        if gh('api', f'repos/{self.repo}/commits/{release_source_ref(value)}')['sha'] != self.source:
            raise ValueError('Release does not match build source')
        refs = gh('api', f'repos/{self.repo}/git/matching-refs/tags/{self.tag}')
        if any(r['ref'] == 'refs/tags/' + self.tag for r in refs):
            if gh('api', f'repos/{self.repo}/commits/{self.tag}')['sha'] != self.source:
                raise ValueError('Release tag does not match build source')
        self.directory.mkdir(parents=True, exist_ok=True)
        signer = load(ROOT / 'mirror/sign-forkop-release.py')
        assets = []
        for package in signer.PACKAGES:
            for ext in ('apk', 'ipk'):
                name = f'{package}_{self.version}.{ext}'
                run('gh', 'release', 'download', self.tag, '-R', self.repo, '-p', name, '-D', self.directory, '--clobber')
                path = self.directory / name
                assets.append(dict(file=name, package=package, format=ext, version=signer.apk_version(self.version) if ext == 'apk' else self.version,
                                   architecture='noarch' if ext == 'apk' else 'all', size=path.stat().st_size, sha256=digest(path)))
        verify_uploaded(release, self.directory, [a['file'] for a in assets])
        manifest = dict(version=self.version, source_commit=self.source, apk_signed=False, assets=assets)
        if self.xrust_version is not None:
            manifest['xrust_version'] = self.xrust_version
        signer.validate(self.directory, manifest)
        (self.directory / 'forkop-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        remote = f'/srv/mirror/build/forkop-finalize/{self.tag}-{self.source[:12]}'
        self.remote(f'umask 077; mkdir -p {shlex.quote(remote)}')
        run(*self.scp, ROOT / 'mirror/sign-forkop-release.py', *[self.directory / a['file'] for a in assets],
            self.directory / 'forkop-manifest.json', f'{HOST}:{remote}/')
        print(self.remote(f'python3 {remote}/sign-forkop-release.py {remote} --apk-tool {APK} --sign-key {KEY} --public-key {PUBLIC_KEY}'), flush=True)
        names = [a['file'] for a in assets] + ['forkop-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']
        for name in names:
            run(*self.scp, f'{HOST}:{remote}/{name}', self.directory / name)
        final = json.loads((self.directory / 'forkop-manifest.json').read_text())
        signer.validate(self.directory, final, signed=True)
        if (final['source_commit'] != self.source or final['version'] != self.version or
                final.get('xrust_version') != self.xrust_version):
            raise ValueError('Signing changed the source commit or release versions')
        if not self.current()['isDraft']:
            raise ValueError('Release became public during signing; refusing to replace assets')
        run('gh', 'release', 'upload', self.tag, '-R', self.repo, '--clobber', *[self.directory / n for n in names])
        verify_uploaded(self.current(), self.directory, names)
        return names

    def verify_signatures(self):
        manifest_name = 'forkop-manifest.json' if self.project == 'forkop' else 'openwrt-manifest.json'
        manifest = json.loads((self.directory / manifest_name).read_text())
        trusted = self.remote(f'sha256sum {PUBLIC_KEY}').split()[0]
        if digest(self.directory / 'forkop-apk.pem') != trusted:
            raise ValueError('Release public key differs from the trusted mirror key')
        remote = f'/srv/mirror/build/release-verify/{self.project}-{self.tag}-{self.source[:12]}'
        self.remote(f'umask 077; mkdir -p {remote}')
        packages = [a['file'] for a in manifest['assets'] if a['format'] == 'apk']
        run(*self.scp, *[self.directory / n for n in packages], f'{HOST}:{remote}/')
        print(self.remote(f'{APK} --keys-dir /srv/mirror/public/forkop verify ' + ' '.join(f'{remote}/{n}' for n in packages)), flush=True)

    def finalize(self):
        initial = self.current()
        if not initial['isDraft']:
            # Public assets are immutable. Resume can only verify them and sync.
            self.directory.mkdir(parents=True, exist_ok=True)
            run('gh', 'release', 'download', self.tag, '-R', self.repo, '-D', self.directory, '--clobber')
            filename = 'forkop-manifest.json' if self.project == 'forkop' else 'openwrt-manifest.json'
            if self.project == 'forkop':
                manifest = json.loads((self.directory / filename).read_text())
                load(ROOT / 'mirror/sign-forkop-release.py').validate(self.directory, manifest, signed=True)
                if manifest['source_commit'] != self.source or manifest['version'] != self.version:
                    raise ValueError('Public source/version mismatch')
                if self.xrust_version is not None and manifest.get('xrust_version') != self.xrust_version:
                    raise ValueError('Published Forkop release has a different Xrust pin')
                if version_key(self.version)[0] >= 3:
                    verify_xrust_pin(manifest['xrust_version'])
            else:
                manifest = load(XRUST_FINALIZE).validate(self.directory, self.version, signed=True)
                if manifest['binary_source_commit'] != self.source:
                    raise ValueError('Public source mismatch')
                verify_openwrt_source(self.version, self.source)
                self.archive_only |= manifest.get('minimum_forkop_major') == 3
            names = [a['file'] for a in manifest['assets']] + [filename, 'forkop-apk.pem', 'SHA256SUMS']
            verify_uploaded(self.current(), self.directory, names)
            self.verify_signatures()
            return
        if self.project == 'forkop':
            if version_key(self.version)[0] >= 3:
                verify_xrust_pin(self.xrust_version, self.xrust_revision)
            self.finalize_forkop()
        else:
            verify_openwrt_source(self.version, self.source)
            run(sys.executable, XRUST_FINALIZE, '--tag', self.tag,
                '--ssh-key', self.args.ssh_key, '--output', self.directory)
            manifest = json.loads((self.directory / 'openwrt-manifest.json').read_text())
            self.archive_only |= manifest.get('minimum_forkop_major') == 3
        self.verify_signatures()
        args = ['gh', 'release', 'edit', self.tag, '-R', self.repo, '--draft=false']
        if self.project == 'rust-x':
            current = self.current()
            expected = [a['file'] for a in manifest['assets']] + [
                'openwrt-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']
            if (not current['isDraft'] or current['databaseId'] != initial['databaseId'] or
                    sorted(a['name'] for a in current['assets']) != sorted(expected)):
                raise ValueError('Xrust draft changed or contains unexpected assets')
            verify_uploaded(current, self.directory, expected)
            args.append('--latest=true')
        run(*args)

    def sync(self):
        if self.project == 'rust-x':
            manifest = json.loads((self.directory / 'openwrt-manifest.json').read_text())
            native_xrust = manifest.get('minimum_forkop_major') == 3
            self.archive_only |= native_xrust
            if not self.archive_only:
                previous = public_json(BASE + '/forkop/rust-x/latest.json')
                if version_key(previous['version']) > version_key(self.version):
                    raise ValueError('Refusing to downgrade the Xrust mirror pointer')
            remote = f'/srv/mirror/build/rust-x-publish/{self.tag}-{self.source[:12]}'
            self.remote(f'umask 077; mkdir -p {remote}')
            names = [a['file'] for a in manifest['assets']] + ['openwrt-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']
            run(*self.scp, ROOT / 'mirror/publish-rust-x.py', *[self.directory / n for n in names], f'{HOST}:{remote}/')
            pointer_option = '' if self.archive_only else ' --latest'
            print(self.remote(f'python3 {remote}/publish-rust-x.py {remote} /srv/mirror/public/forkop/rust-x{pointer_option}'), flush=True)
            archived = public_json(BASE + f'/forkop/rust-x/releases/{self.version}/manifest.json')
            if archived['binary_source_commit'] != self.source:
                raise ValueError('Xrust mirror manifest mismatch')
            if not self.archive_only:
                latest = wait_mirror(BASE + '/forkop/rust-x/latest.json', self.version, self.args.timeout)
                if latest != archived:
                    raise ValueError('Xrust latest pointer differs from the archived manifest')
            if native_xrust:
                if archived.get('minimum_forkop_major') != 3:
                    raise ValueError('Xrust archive lost its minimum Forkop version')
            else:
                catalog = public_json(BASE + '/forkop/rust-x/releases.json')
                entry = next(r for r in catalog['releases'] if r['version'] == self.version)
                if entry['assets'] != archived['assets']:
                    raise ValueError('Xrust release catalog mismatch')
            local = {a['file']: a for a in manifest['assets']}
            archived_names = [asset['file'] for asset in archived['assets']]
            if not local or len(archived_names) != len(local) or set(archived_names) != local.keys():
                raise ValueError('Xrust mirror package list differs from signed release')
            for asset in archived['assets']:
                if asset['sha256'] != local[asset['file']]['sha256'] or asset['size'] != local[asset['file']]['size']:
                    raise ValueError('Xrust mirror differs from signed release')
                verify_mirror_asset(asset['url'], asset['size'], asset['sha256'])
        else:
            canary = '-canary.' in self.version
            service = 'forkop-canary-mirror.service' if canary else 'forkop-mirror.service'
            manifest = json.loads((self.directory / 'forkop-manifest.json').read_text())
            if not canary:
                remote = f'/srv/mirror/build/forkop-stable/{self.tag}-{self.source[:12]}'
                self.remote(f'umask 077; mkdir -p {remote}')
                names = [a['file'] for a in manifest['assets']] + ['forkop-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']
                run(*self.scp, ROOT / 'mirror/sign-forkop-release.py', ROOT / 'mirror/publish-forkop-stable.py',
                    *[self.directory / n for n in names], f'{HOST}:{remote}/')
                print(self.remote(f'flock /run/lock/forkop-git-build.lock python3 {remote}/publish-forkop-stable.py {remote}'), flush=True)
            url = BASE + '/forkop/updates/' + ('canary.json' if canary else 'stable.json')
            # GitHub's anonymous release-list cache can lag behind publication.
            # Re-run the existing service until its public pointer agrees.
            deadline = time.monotonic() + self.args.timeout
            while time.monotonic() < deadline:
                self.remote(f'systemctl start --no-block {service}')
                time.sleep(10)
                latest = public_json(url)
                if latest.get('tag_name') == self.tag:
                    break
            else:
                raise TimeoutError('Mirror did not select the requested release; use --resume')
            prefix = 'canary/releases' if canary else 'releases'
            archived = public_json(BASE + f'/forkop/updates/{prefix}/{self.tag}/release.json')
            catalog = public_json(BASE + '/forkop/updates/releases.json')
            entry = next(r for r in catalog['releases'] if r['tag_name'] == self.tag)
            if latest != archived or len(latest['assets']) != 6:
                raise ValueError('Forkop mirror manifest mismatch')
            if any(item.get('xrust_version') != manifest.get('xrust_version') for item in (latest, entry)):
                raise ValueError('Forkop mirror Xrust version differs from the published release')
            for asset in latest['assets']:
                data = fetch(BASE + asset['browser_download_url'])
                if hashlib.sha256(data).hexdigest() != asset['sha256'] or asset['sha256'] != digest(self.directory / asset['name']):
                    raise ValueError('Forkop mirror package mismatch')
                if next(a for a in entry['assets'] if a['name'] == asset['name'])['sha256'] != asset['sha256']:
                    raise ValueError('Forkop catalog mismatch')
        print(f'{self.repo} {self.tag}: signed, published, mirror verified', flush=True)


def optional_public_json(url):
    try:
        return public_json(url)
    except HTTPError as error:
        if error.code != 404:
            raise
        return None


def archived_lite_core(pin, revision=None):
    if (not isinstance(pin, str) or not re.fullmatch(r'\d+\.\d+\.\d+', pin) or
            (revision is not None and (type(revision) is not int or revision <= 0))):
        raise ValueError('Invalid Xrust Lite pin')
    manifest = optional_public_json(f'{LITE_BASE}/rust-x/releases/{pin}/manifest.json')
    if manifest is not None:
        archived_revision = manifest.get('package_revision')
        if (manifest.get('schema') != 1 or manifest.get('name') != 'rust-x-lite' or
                manifest.get('edition') != 'lite' or manifest.get('version') != pin or
                type(archived_revision) is not int or archived_revision <= 0 or
                (revision is not None and archived_revision != revision) or manifest.get('apk_signed') is not True or
                not re.fullmatch(r'[0-9a-f]{40}', manifest.get('binary_source_commit', ''))):
            raise ValueError('The Xrust Lite archive does not match the requested signed pin')
    return manifest


def lite_artifact_run(repo, source, name, expected_run=None):
    workflow_name = 'Release' if repo == 'Screamshow/xrust' else 'Build packages'
    running = None
    checked_runs = set()
    rows = gh('api', '--paginate', '--slurp', f'repos/{repo}/actions/artifacts?name={name}&per_page=100')
    for page in rows:
        for artifact in page['artifacts']:
            run_info = artifact.get('workflow_run') or {}
            run_id = run_info.get('id')
            if (artifact['name'] != name or artifact['expired'] or run_info.get('head_sha') != source or
                    type(run_id) is not int or run_id <= 0 or run_id in checked_runs or
                    (expected_run is not None and run_id != expected_run)):
                continue
            checked_runs.add(run_id)
            state = gh('run', 'view', run_id, '-R', repo, '--json', 'status,conclusion,workflowName,headSha')
            if state['headSha'] != source or state['workflowName'] != workflow_name:
                continue
            if state['status'] == 'completed':
                if state['conclusion'] == 'success':
                    return run_id, None
            elif running is None:
                running = run_id
    return None, running


def require_lite_artifact(args, repo, source, version):
    is_core = repo == 'Screamshow/xrust'
    name = f'xrust-lite-openwrt-{version}' if is_core else f'lite-files-{version}'
    run_id, running = lite_artifact_run(repo, source, name)
    if run_id is not None:
        return run_id
    if running is not None:
        try:
            wait_run(repo, running, source, args.timeout)
        except BuildFailed:
            if not args.resume:
                raise
        else:
            run_id, _ = lite_artifact_run(repo, source, name, expected_run=running)
            if run_id is not None:
                return run_id
    if not args.resume:
        raise RuntimeError(f'No available {name} artifact for {source} in {repo}; continue with --resume')

    tag = f'rust-x-v{version}' if is_core else version
    if gh('api', f'repos/{repo}/commits/{tag}')['sha'] != source:
        raise ValueError('Lite recovery tag does not point to the exact release source')

    workflow = 'release.yml' if is_core else 'build.yml'
    if is_core:
        definition = github_contents(repo, f'.github/workflows/{workflow}', source)
        if not re.search(rb'^[ \t]+lite_only:[ \t]*(?:#[^\r\n]*)?\r?$', definition, re.M):
            raise RuntimeError(f'Xrust {version} predates tagged Lite recovery. '
                               'Restore the original signed Lite archive from backup.')
    runs = f'repos/{repo}/actions/workflows/{workflow}/runs'
    previous = gh('api', f'{runs}?branch={tag}&head_sha={source}&event=workflow_dispatch&per_page=100')
    run_id = next((item['id'] for item in previous['workflow_runs']
                   if item['head_sha'] == source and item['status'] != 'completed'), None)
    if run_id is None:
        inputs = (['-f', f'inputs[tag]={tag}', '-F', 'inputs[lite_only]=true'] if is_core else
                  ['-f', f'inputs[release_tag]={tag}', '-F', 'inputs[publish_release]=false'])
        dispatched = gh('api', f'repos/{repo}/actions/workflows/{workflow}/dispatches',
                        '-H', 'X-GitHub-Api-Version: ' + GITHUB_DISPATCH_API_VERSION, '-f', f'ref={tag}', *inputs)
        run_id = dispatched.get('workflow_run_id')
        if type(run_id) is not int or run_id <= 0:
            raise ValueError('GitHub did not return the Lite recovery run ID')
    wait_run(repo, run_id, source, args.timeout)
    artifact_run, _ = lite_artifact_run(repo, source, name, expected_run=run_id)
    if artifact_run is None:
        raise RuntimeError(f'Build {run_id} did not produce {name}; check the Lite build logs')
    return artifact_run


def github_contents(repo, path, source):
    value = gh('api', f'repos/{repo}/contents/{path}?ref={source}')
    return base64.b64decode(value['content'])


def verify_public_lite_core(manifest, source):
    if manifest is None or manifest['binary_source_commit'] != source:
        raise ValueError('The public Xrust Lite archive differs from the expected source')
    base = f"{LITE_BASE}/rust-x/releases/{manifest['version']}"
    for asset in manifest['assets']:
        verify_mirror_asset(f'{base}/{asset["file"]}', asset['size'], asset['sha256'])


def verify_existing_lite(release):
    channel = 'canary' if '-canary.' in release.version else 'stable'
    archive = ('canary/' if channel == 'canary' else '') + f'releases/{release.version}'
    base = f'{LITE_BASE}/updates/{archive}'
    pointer = optional_public_json(f'{LITE_BASE}/updates/{channel}.json')
    if pointer is None or pointer.get('tag_name') != release.version:
        return False
    app = public_json(f'{base}/forkop-manifest.json')
    if (app.get('edition') != 'lite' or app.get('source_commit') != release.source or
            app.get('version') != release.version or app.get('apk_signed') is not True or
            pointer != public_json(f'{base}/release.json') or
            pointer.get('xrust_version') != app.get('xrust_version') or
            pointer.get('xrust_revision') != app.get('xrust_revision')):
        raise ValueError('Existing Forkop Lite release differs from the standard release source or pin')
    core = archived_lite_core(app['xrust_version'], app['xrust_revision'])
    if core is None:
        return False
    catalog = public_json(f'{LITE_BASE}/updates/releases.json')
    if not any(value.get('tag_name') == release.version and value.get('edition') == 'lite'
               for value in catalog['releases']):
        return False
    if channel == 'stable':
        installers = {'install.sh': '/forkop/lite/install.sh', 'install-lite.sh': '/forkop/install-lite.sh'}
        for name, route in installers.items():
            expected = github_contents(release.repo, name, release.source)
            try:
                if fetch(BASE + route) != expected:
                    return False
            except HTTPError as error:
                if error.code == 404:
                    return False
                raise
    for origin, manifest in ((base, app), (f"{LITE_BASE}/rust-x/releases/{core['version']}", core)):
        for asset in manifest['assets']:
            verify_mirror_asset(f'{origin}/{asset["file"]}', asset['size'], asset['sha256'])
    print(f'Forkop X Lite {release.version}: existing signed mirror release verified', flush=True)
    return True


def publish_lite(args):
    version = args.lite
    app_repo = 'Screamshow/forkop-x'
    core_repo = 'Screamshow/xrust'
    local_build = args.lite_app_dir is not None
    if local_build:
        app_source = args.lite_app_source
    else:
        app_run = gh('run', 'view', args.lite_app_run, '-R', app_repo, '--json', 'headSha,conclusion,workflowName')
        if app_run['conclusion'] != 'success' or app_run['workflowName'] != 'Build packages':
            raise ValueError('Lite publication requires a successful Forkop release workflow')
        app_source = app_run['headSha']
        if args.lite_app_source is not None and app_source != args.lite_app_source:
            raise ValueError('Forkop Lite workflow does not match the standard release source')
    if re.fullmatch(r'[0-9a-f]{40}', app_source) is None:
        raise ValueError('Invalid Forkop source commit')
    pin, revision = github_contents(app_repo, 'forkop/xrust-pin', app_source).decode('ascii').split()
    if re.fullmatch(r'\d+\.\d+\.\d+', pin) is None or re.fullmatch(r'[1-9]\d*', revision) is None:
        raise ValueError('Invalid Xrust pin in the Forkop build source')
    reused_core = None
    if local_build:
        core_source = args.lite_core_source
        if gh('api', f'repos/{core_repo}/commits/{core_source}')['sha'] != core_source:
            raise ValueError('Xrust Lite source must identify an exact published commit')
        cargo_version = re.search(r'^version = "([^"]+)"$', github_contents(core_repo, 'Cargo.toml', core_source).decode(), re.M)
        if cargo_version is None or cargo_version[1] != pin:
            raise ValueError('Xrust Lite source version does not match the Forkop pin')
    else:
        if args.lite_core_run is None:
            reused_core = archived_lite_core(pin, int(revision))
        if reused_core is not None:
            core_source = reused_core['binary_source_commit']
        else:
            core_source = gh('api', f'repos/{core_repo}/commits/rust-x-v{pin}')['sha']
            core_run_id = args.lite_core_run or require_lite_artifact(args, core_repo, core_source, pin)
            core_run = gh('run', 'view', core_run_id, '-R', core_repo, '--json', 'headSha,conclusion,workflowName')
            if (core_run['conclusion'] != 'success' or core_run['workflowName'] != 'Release' or
                    core_run['headSha'] != core_source):
                raise ValueError('Lite publication requires a successful Xrust release workflow at the pinned source')
    if re.fullmatch(r'[0-9a-f]{40}', core_source) is None:
        raise ValueError('Invalid Xrust source commit')
    if not args.ssh_key.is_file():
        raise ValueError('Mirror SSH identity file is missing')
    ssh = ['ssh', '-i', args.ssh_key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes', HOST]
    scp = ['scp', '-i', args.ssh_key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes']
    directory = args.output / f'forkop-lite-{version}'
    directory.mkdir(parents=True, exist_ok=True)
    channel = 'canary' if '-canary.' in version else 'stable'
    archive = ('canary/' if channel == 'canary' else '') + f'releases/{version}'
    with tempfile.TemporaryDirectory(prefix='forkop-lite-release-') as temporary:
        app, core = Path(temporary) / 'app', Path(temporary) / 'core'
        if local_build:
            import shutil
            shutil.copytree(args.lite_app_dir, app)
            shutil.copytree(args.lite_core_dir, core)
        else:
            run('gh', 'run', 'download', args.lite_app_run, '-R', app_repo, '-n', f'lite-files-{version}', '-D', app)
            if reused_core is None:
                run('gh', 'run', 'download', core_run_id, '-R', core_repo, '-n', f'xrust-lite-openwrt-{pin}', '-D', core)
        if reused_core is None:
            core_manifest = json.loads((core / 'openwrt-manifest.json').read_text())
            if (core_manifest.get('edition') != 'lite' or core_manifest.get('version') != pin or
                    core_manifest.get('binary_source_commit') != core_source or core_manifest.get('apk_signed') is not False):
                raise ValueError('Xrust Lite build does not match the pinned release')
        signer = load(ROOT / 'mirror/sign-forkop-release.py')
        assets = []
        for package in ('forkop-lite', 'luci-app-forkop-lite', 'luci-i18n-forkop-lite-ru'):
            for fmt in ('apk', 'ipk'):
                name = f'{package}_{version}.{fmt}'
                artifact = app / name
                assets.append(dict(file=name, package=package, format=fmt,
                                   architecture='noarch' if fmt == 'apk' else 'all',
                                   version=signer.apk_version(version) if fmt == 'apk' else version,
                                   size=artifact.stat().st_size, sha256=digest(artifact)))
        manifest_path = app / 'forkop-manifest.json'
        manifest_path.write_text(json.dumps(dict(edition='lite', version=version, source_commit=app_source,
                                                 xrust_version=pin, xrust_revision=int(revision),
                                                 apk_signed=False, assets=assets), indent=2) + '\n')
        installers = []
        for name in ('install.sh', 'install-lite.sh'):
            path = Path(temporary) / name
            path.write_bytes(github_contents(app_repo, name, app_source))
            installers.append(path)
        remote = run(*ssh, 'umask 077; mktemp -d /srv/mirror/build/forkop-lite.XXXXXXXX', capture=True)
        if re.fullmatch(r'/srv/mirror/build/forkop-lite\.[A-Za-z0-9]+', remote) is None:
            raise ValueError('Unexpected mirror staging directory')
        run(*ssh, f'mkdir {remote}/app' + (f' {remote}/core' if reused_core is None else ''))
        run(*scp, ROOT / 'mirror/sign-forkop-release.py', ROOT / 'mirror/publish-forkop-lite.py',
            ROOT / 'mirror/publish-rust-x.py', ROOT / 'scripts/write-release-catalog.py', *installers, f'{HOST}:{remote}/')
        run(*scp, manifest_path, *[app / asset['file'] for asset in assets], f'{HOST}:{remote}/app/')
        # Enumerate locally by extension and let the signer validate the complete manifest.
        options = f'--edition lite --apk-tool {APK} --sign-key {KEY} --public-key {PUBLIC_KEY}'
        core_archive = f'{LITE_ROOT}/rust-x/releases/{pin}'
        core_directory = core_archive if reused_core is not None else f'{remote}/core'
        commands = [
            f'python3 {remote}/sign-forkop-release.py {remote}/app {options}'
            f' --reuse-signed-from {LITE_ROOT}/updates/{archive}',
        ]
        if reused_core is None:
            run(*scp, core / 'openwrt-manifest.json', *sorted(core.glob('rust-x-lite_*.apk')),
                *sorted(core.glob('rust-x-lite_*.ipk')), f'{HOST}:{remote}/core/')
            commands.append(f'python3 {remote}/sign-forkop-release.py {core_directory} {options}'
                            f' --project rust-x --reuse-signed-from {core_archive}')
        commands.append(f'python3 {remote}/publish-forkop-lite.py {remote}/app {core_directory} --apk-tool {APK}')
        if channel == 'stable':
            # The Lite installer is built from the same source as the full
            # installer and served on a separate path.
            for src, target in (('install.sh', f'{LITE_ROOT}/install.sh'),
                                ('install-lite.sh', f'{LITE_ROOT}/../install-lite.sh')):
                commands.append(f'install -m 0755 {remote}/{src} {target}.pending && mv {target}.pending {target}')
        run(*ssh, f'flock -w {args.timeout} /run/lock/forkop-lite-release.lock sh -c ' +
            shlex.quote(' && '.join(commands)))
        for name, metadata in [('app', 'forkop-manifest.json'), ('core', 'openwrt-manifest.json')]:
            staging = directory / name
            staging.mkdir(exist_ok=True)
            source_directory = core_directory if name == 'core' else f'{remote}/app'
            run(*scp, f'{HOST}:{source_directory}/{metadata}', staging / metadata)
        if channel == 'stable':
            for installer, route in zip(installers, ('/forkop/lite/install.sh', '/forkop/install-lite.sh'), strict=True):
                verify_mirror_asset(BASE + route, installer.stat().st_size, digest(installer))
    updates = BASE + '/forkop/lite/updates'
    signed_app = json.loads((directory / 'app/forkop-manifest.json').read_text())
    signed_core = json.loads((directory / 'core/openwrt-manifest.json').read_text())
    pointer = wait_mirror(f'{updates}/{channel}.json', version, args.timeout)
    archived = public_json(f'{updates}/{archive}/release.json')
    catalog = public_json(f'{updates}/releases.json')
    if pointer != archived or archived.get('edition') != 'lite' or archived.get('tag_name') != version or not any(
            release.get('tag_name') == version and release.get('edition') == 'lite' for release in catalog['releases']):
        raise ValueError('Forkop Lite mirror channel and archive do not match')
    core_base = BASE + f'/forkop/lite/rust-x/releases/{pin}'
    published_core = public_json(f'{core_base}/manifest.json')
    if (published_core.get('name') != 'rust-x-lite' or published_core.get('apk_signed') is not True or
            published_core.get('package_revision') != int(revision) or published_core.get('version') != pin or
            published_core.get('binary_source_commit') != core_source or archived.get('xrust_version') != pin):
        raise ValueError('Xrust Lite mirror archive does not match the release pin')
    for base, manifest in ((f'{updates}/{archive}', signed_app), (core_base, signed_core)):
        for asset in manifest['assets']:
            verify_mirror_asset(f'{base}/{asset["file"]}', asset['size'], asset['sha256'])
    print(f'Forkop X Lite {version} with Xrust Lite {pin}: signed, mirror verified', flush=True)


def publish_automatic_lite(args, release):
    if version_key(release.version)[0] < 3:
        return
    files = gh('api', f'repos/{release.repo}/contents?ref={release.source}')
    if not any(item['name'] == 'install-lite.sh' for item in files):
        return
    if args.resume and verify_existing_lite(release):
        return
    args.lite = release.version
    args.lite_app_source = release.source
    args.lite_app_run = require_lite_artifact(args, release.repo, release.source, release.version)
    publish_lite(args)


def publish_automatic_xrust_lite(args, release):
    scripts = gh('api', f'repos/{release.repo}/contents/scripts?ref={release.source}')
    if not any(item['name'] == 'build_openwrt_lite.sh' for item in scripts):
        return
    version = release.version
    existing = archived_lite_core(version)
    if existing is not None:
        verify_public_lite_core(existing, release.source)
        return
    run_id = require_lite_artifact(args, release.repo, release.source, version)
    run_info = gh('run', 'view', run_id, '-R', release.repo, '--json', 'headSha,conclusion,workflowName')
    if run_info['conclusion'] != 'success' or run_info['workflowName'] != 'Release' or run_info['headSha'] != release.source:
        raise ValueError('Xrust Lite publication requires a successful Xrust release workflow at the pinned source')
    with tempfile.TemporaryDirectory(prefix='xrust-lite-release-') as temporary:
        core = Path(temporary)
        run('gh', 'run', 'download', run_id, '-R', release.repo, '-n', f'xrust-lite-openwrt-{version}', '-D', core)
        manifest = json.loads((core / 'openwrt-manifest.json').read_text())
        if (manifest.get('version') != version or manifest.get('binary_source_commit') != release.source or
                manifest.get('apk_signed') is not False):
            raise ValueError('Xrust Lite build does not match the standard release source')
        signer = load(ROOT / 'mirror/sign-forkop-release.py')
        revision = signer.validate_lite_core(core, manifest)
        remote = release.remote('umask 077; mktemp -d /srv/mirror/build/xrust-lite.XXXXXXXX')
        if re.fullmatch(r'/srv/mirror/build/xrust-lite\.[A-Za-z0-9]+', remote) is None:
            raise ValueError('Unexpected Xrust Lite staging directory')
        run(*release.scp, ROOT / 'mirror/sign-forkop-release.py', ROOT / 'mirror/publish-forkop-lite.py',
            ROOT / 'mirror/publish-rust-x.py', ROOT / 'scripts/write-release-catalog.py',
            core / 'openwrt-manifest.json', *[core / asset['file'] for asset in manifest['assets']], f'{HOST}:{remote}/')
        sign = (f'python3 {remote}/sign-forkop-release.py {remote} --edition lite --project rust-x'
                f' --apk-tool {APK} --sign-key {KEY} --public-key {PUBLIC_KEY}'
                f' --reuse-signed-from {LITE_ROOT}/rust-x/releases/{version}')
        publish = f'python3 {remote}/publish-forkop-lite.py {remote} --apk-tool {APK}'
        release.remote(f'flock -w {args.timeout} /run/lock/forkop-lite-release.lock sh -c ' +
                       shlex.quote(f'{sign} && {publish}'))
    verify_public_lite_core(archived_lite_core(version, revision), release.source)
    print(f'Xrust Lite {version}: signed, mirror verified', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--forkop', metavar='VERSION')
    parser.add_argument('--rust', metavar='VERSION')
    parser.add_argument('--draft-only', action='store_true',
                        help='Create the remote Xrust tag/build and stop before signing and publishing')
    parser.add_argument('--xrust-version', metavar='VERSION', help='Exact Xrust release for Forkop 3.x')
    parser.add_argument('--ssh-key', type=Path, default=DEFAULT_SSH)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/signed-releases')
    parser.add_argument('--timeout', type=int, default=1800)
    parser.add_argument('--resume', action='store_true', help='Continue a draft, or verify and sync an already signed public release')
    args = parser.parse_args()
    if args.draft_only and (not args.rust or args.forkop):
        parser.error('--draft-only requires --rust alone')
    if not args.forkop and not args.rust:
        parser.error('Specify --forkop and/or --rust')
    if args.timeout <= 0:
        parser.error('--timeout must be positive')
    projects = [('forkop', args.forkop), ('rust-x', args.rust)]
    for project, version in projects:
        if version:
            pattern = r'\d+\.\d+\.\d+(-canary\.\d+)?' if project == 'forkop' else r'\d+\.\d+\.\d+'
            if not re.fullmatch(pattern, version):
                parser.error(f'Invalid {project} version')
    if args.xrust_version is not None and (not args.forkop or version_key(args.forkop)[0] < 3 or
            not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', args.xrust_version)):
        parser.error('--xrust-version requires Forkop 3.x and an exact x.y.z Xrust release')
    if args.forkop and version_key(args.forkop)[0] >= 3 and args.rust:
        if args.xrust_version is not None and args.xrust_version != args.rust:
            parser.error('--rust must match the Xrust pin when publishing both projects together')
        args.xrust_version = args.rust
        projects.reverse()
    releases = [Release(args, project, version) for project, version in projects if version]
    if args.rust and not XRUST_FINALIZE.is_file():
        parser.error('Xrust main checkout required at artifacts/xrust')
    for release in releases:
        release.preflight()
    for release in releases:
        release.build()
        if args.draft_only:
            print('Stopped before signing and sync. Verify Full sources before --resume.')
            return
        release.finalize()
        release.sync()


if __name__ == '__main__':
    main()
