import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from test_signed_release import ROOT, archive, module


publisher = module('lite_publisher', ROOT / 'mirror/publish-forkop-lite.py')
signer = publisher.signer
KEY = b'trusted fixture key'


class LiteReleaseTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.core = self.root / 'core'
        self.make_core()

    def signed_manifest(self, directory, filename, assets, **fields):
        directory.mkdir(exist_ok=True)
        for asset in assets:
            data = b'fixture APK'
            if asset['format'] == 'ipk':
                control = (f'Package: {asset["package"]}\nVersion: {asset["version"]}\n'
                           f'Architecture: {asset["architecture"]}\n').encode()
                data = archive('./control.tar.gz', archive('./control', control))
            else:
                asset['signed'] = True
            asset.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())
            (directory / asset['file']).write_bytes(data)
        manifest = dict(edition='lite', apk_signed=True, assets=assets,
                        signing_public_key_sha256=hashlib.sha256(KEY).hexdigest(), **fields)
        (directory / filename).write_text(json.dumps(manifest))
        (directory / 'forkop-apk.pem').write_bytes(KEY)
        (directory / 'SHA256SUMS').write_text(''.join(f'{a["sha256"]}  {a["file"]}\n' for a in assets))

    def make_core(self, architectures=signer.LITE_ARCHES):
        version = '0.0.53'
        assets = []
        for arch in sorted(architectures):
            for fmt in ('apk', 'ipk'):
                revision = version + ('-r1' if fmt == 'apk' else '-1')
                name = f'rust-x-lite_{revision}_{arch}.{fmt}'
                assets.append(dict(file=name, package='rust-x-lite', architecture=arch,
                                   format=fmt, version=revision, installed_size=32768))
        self.signed_manifest(self.core, 'openwrt-manifest.json', assets, version=version,
                             binary_source_commit='a' * 40, packaging_script_sha256='b' * 64,
                             minimum_forkop_major=3)

    def make_app(self, version='3.2.0-canary.1', revision=1):
        directory = self.root / version
        assets = []
        for package in signer.LITE_PACKAGES:
            for fmt, arch in (('apk', 'noarch'), ('ipk', 'all')):
                assets.append(dict(file=f'{package}_{version}.{fmt}', package=package,
                                   architecture=arch, format=fmt,
                                   version=signer.apk_version(version) if fmt == 'apk' else version))
        self.signed_manifest(directory, 'forkop-manifest.json', assets, version=version,
                             source_commit='c' * 40, xrust_version='0.0.53', xrust_revision=revision)
        return directory

    def verify(self, app, expected_apks=6):
        with (patch.object(signer, 'check_apk_identity') as identity,
              patch.object(publisher.subprocess, 'run') as verify):
            result = publisher.verify_signed_inputs(app, self.core, KEY, 'fixture-apk')
        self.assertEqual(identity.call_count, expected_apks)
        self.assertEqual(verify.call_count, 2)
        for call in verify.call_args_list:
            self.assertEqual(call.args[0][3], 'verify')
            self.assertTrue(call.kwargs['check'])
        return result

    def test_extended_core_packages_and_architecture_pairing(self):
        app = self.make_app('3.2.0')
        self.make_core(signer.LITE_EXTENDED_ARCHES)
        verified = self.verify(app, expected_apks=8)
        publisher.publish_locked(app, self.core, self.root, verified)
        core = json.loads((self.root / 'lite/rust-x/releases/0.0.53/manifest.json').read_text())
        self.assertEqual({asset['architecture'] for asset in core['assets']}, signer.LITE_EXTENDED_ARCHES)
        manifest = json.loads((self.core / 'openwrt-manifest.json').read_text())
        manifest['assets'].pop()
        with self.assertRaisesRegex(ValueError, 'Incomplete'):
            signer.validate_lite_core(self.core, manifest, signed=True)

    def test_lite_canary_and_stable_publish_with_same_pinned_core(self):
        full = self.root / 'updates'
        full.mkdir()
        (full / 'latest.json').write_text('normal Forkop pointer')
        for version, channel in (('3.2.0-canary.1', 'canary'), ('3.2.0', 'stable')):
            app = self.make_app(version)
            verified = self.verify(app)
            publisher.publish_locked(app, self.core, self.root, verified)
            publisher.publish_locked(app, self.core, self.root, verified)
            pointer = json.loads((self.root / f'lite/updates/{channel}.json').read_text())
            _, release = publisher.make_release(verified[0])
            self.assertEqual(pointer, release)
            expected_prefix = '/forkop/lite/updates/' + ('canary/' if channel == 'canary' else '')
            self.assertTrue(all(a['browser_download_url'].startswith(expected_prefix)
                                for a in pointer['assets']))
        catalog = json.loads((self.root / 'lite/updates/releases.json').read_text())
        self.assertEqual([a['tag_name'] for a in catalog['releases']], ['3.2.0', '3.2.0-canary.1'])
        core = json.loads((self.root / 'lite/rust-x/releases/0.0.53/manifest.json').read_text())
        self.assertEqual((core['name'], core['package_revision'], len(core['assets'])), ('rust-x-lite', 1, 6))
        self.assertEqual((full / 'latest.json').read_text(), 'normal Forkop pointer')

    def test_rejects_foreign_inputs_and_disagreeing_core_pin(self):
        mismatch = self.make_app(revision=2)
        with self.assertRaisesRegex(ValueError, 'pins disagree'):
            publisher.verify_signed_inputs(mismatch, self.core, KEY, 'fixture-apk')
        app = self.make_app('3.2.0')
        with self.assertRaisesRegex(ValueError, 'signing public key'):
            publisher.verify_signed_inputs(app, self.core, b'foreign key', 'fixture-apk')
        manifest = json.loads((app / 'forkop-manifest.json').read_text())
        with self.assertRaisesRegex(ValueError, 'edition mismatch'):
            signer.validate(app, manifest, signed=True)

    def test_rejects_signature_failure_before_publication(self):
        app = self.make_app()
        with (patch.object(signer, 'check_apk_identity'),
              patch.object(publisher.subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'apk'))):
            with self.assertRaises(subprocess.CalledProcessError):
                publisher.verify_signed_inputs(app, self.core, KEY, 'fixture-apk')
        self.assertFalse((self.root / 'lite').exists())

    def test_refuses_archive_change_and_pointer_rollback(self):
        newer = self.make_app('3.2.0-canary.2')
        verified = self.verify(newer)
        publisher.publish_locked(newer, self.core, self.root, verified)
        pointer = self.root / 'lite/updates/canary.json'
        previous = pointer.read_bytes()
        older = self.make_app()
        with self.assertRaisesRegex(ValueError, 'newer'):
            publisher.publish_locked(older, self.core, self.root, self.verify(older))
        relative, release = publisher.make_release(verified[0])
        pkg = self.root / 'lite/updates' / relative / release['assets'][0]['name']
        pkg.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'immutable'):
            publisher.publish_locked(newer, self.core, self.root, verified)
        self.assertEqual(pointer.read_bytes(), previous)

    def test_reuses_signatures_only_for_the_same_unsigned_build(self):
        app = self.make_app()
        signed = self.root / 'signed'
        path = signed / 'forkop-manifest.json'
        signed.mkdir()
        manifest = json.loads((app / path.name).read_text())
        for asset in manifest['assets']:
            data = (app / asset['file']).read_bytes()
            if asset['format'] == 'apk':
                asset['unsigned_sha256'] = asset['sha256']
                data += b' signed'
                asset.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())
            (signed / asset['file']).write_bytes(data)
        path.write_text(json.dumps(manifest))
        (signed / 'forkop-apk.pem').write_bytes(KEY)
        (signed / 'SHA256SUMS').write_text(signer.checksums(manifest))
        unsigned = json.loads((app / path.name).read_text())
        with (patch.object(signer, 'check_apk_identity'), patch.object(signer.subprocess, 'run')):
            key = app / 'forkop-apk.pem'
            signer.use_archived_signatures(app, app / path.name, unsigned, signed, False, 'fixture-apk', key)
            self.assertEqual((app / path.name).read_bytes(), path.read_bytes())
            self.assertTrue((app / manifest['assets'][0]['file']).read_bytes().endswith(b' signed'))
            with self.assertRaisesRegex(ValueError, 'does not match'):
                signer.use_archived_signatures(app, app / path.name, dict(unsigned, source_commit='f' * 40),
                                               signed, False, 'fixture-apk', key)


if __name__ == '__main__':
    unittest.main()
