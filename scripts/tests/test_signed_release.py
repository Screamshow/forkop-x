import copy
import base64
import hashlib
import importlib.util
import io
import json
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]


def module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


signer = module('signer', ROOT / 'mirror/sign-forkop-release.py')
release = module('release', ROOT / 'scripts/release.py')
stable = module('stable', ROOT / 'mirror/publish-forkop-stable.py')


def archive(name, data):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode='w:gz') as tar:
        member = tarfile.TarInfo(name)
        member.size = len(data)
        tar.addfile(member, io.BytesIO(data))
    return output.getvalue()


class FullSourceGateTests(unittest.TestCase):
    source = 'a' * 40
    version = '0.0.74'
    name = 'xrust-openwrt-0.0.74.tar.gz'
    old = 'xrust-openwrt-0.0.73.tar.gz'
    supplement = 'xrust-openwrt-0.0.73-source-r2.tar.gz'
    base = release.BASE + '/forkop/rust-x/sources/'

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        review = self.directory / 'openwrt-sources'
        review.mkdir()
        for version in (self.version, '0.0.73', '0.0.72'):
            (review / f'{version}.txt').write_text(self.source + '\n')
        (review / f'{self.version}.README.md').write_bytes(b'notice')
        (review / f'{self.version}.txt').write_text(
            self.source + '\nREADME.md sha256=' + hashlib.sha256(b'notice').hexdigest() + '\n')
        self.archives = {self.name: b'new archive', self.old: b'original',
                         self.supplement: b'supplement', 'xrust-openwrt-0.0.72.tar.gz': b'older archive'}
        history = {f'0.0.{i}': release.openwrt_source_name(f'0.0.{i}') for i in range(71, 0, -1)}
        self.archives.update({name: name.encode() for name in history.values()})
        options = ''.join(f'<option value="{name}">{v}</option>' for v, name in history.items())
        self.sums = {name: hashlib.sha256(data).hexdigest() for name, data in self.archives.items()}
        self.sha_rows = ''.join(f'{digest}  {name}\n' for name, digest in self.sums.items()).encode()
        self.index = f"""
            <link rel="alternate" href="{self.old}">
            <select id="version">
                <option value="{self.name}">0.0.74</option>
                <option value="{self.supplement}">0.0.73</option>
                <option value="xrust-openwrt-0.0.72.tar.gz">0.0.72</option>
                {options}
            </select>
            <a id="download" href="{self.name}" download>Download</a>
        """

    def verify(self, version=None, index=None, checksums=None, overrides=None):
        payloads = {self.base + name: data for name, data in self.archives.items()}
        payloads.update({
            self.base: (self.index if index is None else index).encode(),
            self.base + 'SHA256SUMS': self.sha_rows if checksums is None else checksums,
        })
        payloads.update(overrides or {})

        def export(args, *, check):
            self.assertTrue(check)
            path = Path(args[-1])
            path.write_bytes(self.archives[path.name])

        with patch.object(release, 'XRUST_FINALIZE', self.directory / 'finalize_release.py'), \
                patch.object(release, 'fetch', side_effect=payloads.__getitem__) as fetch, \
                patch.object(release.subprocess, 'run', side_effect=export), \
                patch.object(release, 'OPENWRT_SOURCE_73_HASHES',
                             {name: self.sums[name] for name in (self.old, self.supplement)}):
            release.verify_openwrt_source(version or self.version, self.source)
        return [call.args[0] for call in fetch.call_args_list]

    def test_selects_an_older_version_after_adding_a_new_version(self):
        for version in (self.version, '0.0.72'):
            with self.subTest(version=version):
                requests = self.verify(version)
                self.assertIn(self.base + f'xrust-openwrt-{version}.tar.gz', requests)

    def test_version_73_checks_both_immutable_archives(self):
        requests = self.verify('0.0.73')
        self.assertIn(self.base + self.old, requests)
        self.assertIn(self.base + self.supplement, requests)
        for name in (self.old, self.supplement):
            with self.subTest(name=name):
                with self.assertRaisesRegex(ValueError, 'archive mismatch'):
                    self.verify('0.0.73', overrides={self.base + name: b'changed'})
                bogus = hashlib.sha256(b'changed').hexdigest()
                wrong = self.sha_rows.replace(self.sums[name].encode(), bogus.encode())
                with self.assertRaisesRegex(ValueError, 'checksum missing or incorrect'):
                    self.verify('0.0.73', checksums=wrong, overrides={self.base + name: b'changed'})
        default_73 = self.index.replace(f'<option value="{self.name}">0.0.74</option>', '')
        default_73 = default_73.replace(f'href="{self.name}"', f'href="{self.supplement}"')
        self.verify('0.0.73', index=default_73, checksums=self.sha_rows.split(b'\n', 1)[1])

    def test_public_gate_requires_history_even_when_current_archive_matches(self):
        older = 'xrust-openwrt-0.0.72.tar.gz'
        option = f'<option value="{older}">0.0.72</option>'
        row = f'{self.sums[older]}  {older}\n'.encode()
        missing = self.sha_rows.replace(row, b'')
        for html, sums in ((self.index.replace(option, ''), missing),
                           (self.index.replace(option, ''), self.sha_rows),
                           (self.index, missing),
                           (self.index, self.sha_rows.replace(self.sums[self.old].encode(), b'0' * 64))):
            with self.assertRaisesRegex(ValueError, 'source (index|checksum)'):
                self.verify(index=html, checksums=sums)

    def test_legacy_alternate_link_does_not_replace_selector_entry(self):
        wrong_index = self.index.replace(f'value="{self.supplement}"', f'value="{self.old}"')
        with self.assertRaisesRegex(ValueError, 'index version'):
            self.verify('0.0.73', index=wrong_index)

    def test_rejects_missing_ambiguous_or_hidden_controls(self):
        anchor = f'<a id="download" href="{self.name}" download>Download</a>'
        option = f'<option value="{self.name}">0.0.74</option>'
        variants = [
            self.index.replace(anchor, f'<link rel="alternate" href="{self.name}">'),
            self.index.replace(anchor, '<!--' + anchor + '-->'),
            self.index.replace(anchor, '<div hidden>' + anchor + '</div>'),
            self.index.replace(anchor, '<template>' + anchor + '</template>'),
            self.index.replace(anchor, '<title>' + anchor + '</title>'),
            self.index.replace(anchor, anchor.replace('<a ', '<a style="display: none" ')),
            self.index.replace(anchor, anchor.replace(self.name, self.supplement)),
            self.index.replace(anchor, anchor + anchor),
            self.index.replace(option, ''),
            self.index.replace(option, option + option),
            self.index.replace(option, option.replace('<option ', '<option hidden ')),
            self.index.replace(option, option.replace('<option ', '<option label="0.0.72" ')),
            self.index.replace(f'<option value="{self.supplement}"', f'<option selected value="{self.supplement}"'),
            self.index.replace(option, '').replace('</select>', option + '</select>')
                      .replace(f'href="{self.name}"', f'href="{self.supplement}"'),
            self.index.replace('id="version"', 'id="other"') + '<select id="version"></select>',
            '<base href="https://elsewhere.invalid/">' + self.index,
        ]
        for wrong_index in variants:
            with self.subTest(index=wrong_index), self.assertRaisesRegex(ValueError, 'source index'):
                self.verify(index=wrong_index)

    def test_rejects_missing_or_conflicting_checksum_rows(self):
        row = f'{self.sums[self.name]}  {self.name}\n'.encode()
        wrong = f'{"0" * 64}  {self.name}\n'.encode()
        for checksums in (self.sha_rows.replace(row, b''), self.sha_rows + wrong,
                          wrong + self.sha_rows, self.sha_rows + b'invalid\n'):
            with self.subTest(checksums=checksums), self.assertRaisesRegex(ValueError, '[Cc]hecksum'):
                self.verify(checksums=checksums)


class SignatureGateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.manifest = self.make_manifest('2.2.3')

    def make_manifest(self, version):
        manifest = dict(version=version, source_commit='a' * 40, apk_signed=False, assets=[])
        for package in signer.PACKAGES:
            for ext in ('apk', 'ipk'):
                name = f'{package}_{version}.{ext}'
                data = b'unsigned-test-apk'
                if ext == 'ipk':
                    control = f'Package: {package}\nVersion: {version}\nArchitecture: all\n'.encode()
                    data = archive('./control.tar.gz', archive('./control', control))
                (self.directory / name).write_bytes(data)
                manifest['assets'].append(dict(file=name, package=package, format=ext,
                    architecture='noarch' if ext == 'apk' else 'all', version=signer.apk_version(version) if ext == 'apk' else version,
                    size=len(data), sha256=hashlib.sha256(data).hexdigest()))
        return manifest

    def test_accepts_complete_release_with_correct_ipk_identity(self):
        signer.validate(self.directory, self.manifest)

    def test_forkop_3_manifest_requires_an_exact_xrust_release(self):
        manifest = self.make_manifest('3.0.0')
        with self.assertRaisesRegex(ValueError, 'exact Xrust'):
            signer.validate(self.directory, manifest)
        manifest['xrust_version'] = 'latest'
        with self.assertRaisesRegex(ValueError, 'exact Xrust'):
            signer.validate(self.directory, manifest)
        manifest['xrust_version'] = '0.0.44'
        signer.validate(self.directory, manifest)

    def test_full_signer_rejects_a_lite_manifest(self):
        manifest = {**self.manifest, 'edition': 'lite'}
        with self.assertRaisesRegex(ValueError, 'edition mismatch'):
            signer.validate(self.directory, manifest)

    def test_rejects_corruption(self):
        (self.directory / self.manifest['assets'][0]['file']).write_bytes(b'corrupted')
        with self.assertRaisesRegex(ValueError, 'Checksum'):
            signer.validate(self.directory, self.manifest)

    def test_rejects_missing_duplicate_or_traversal_asset(self):
        for kind in ('missing', 'duplicate', 'traversal'):
            with self.subTest(kind=kind):
                manifest = copy.deepcopy(self.manifest)
                if kind == 'missing':
                    manifest['assets'].pop()
                elif kind == 'duplicate':
                    manifest['assets'][-1] = manifest['assets'][0]
                else:
                    manifest['assets'][0]['file'] = '../foreign.apk'
                with self.assertRaisesRegex(ValueError, 'six'):
                    signer.validate(self.directory, manifest)

    def test_rejects_wrong_ipk_control_even_with_matching_hash(self):
        asset = next(a for a in self.manifest['assets'] if a['format'] == 'ipk')
        data = archive('control.tar.gz', archive('control', b'Package: foreign\nVersion: 2.2.3-canary.1\nArchitecture: all\n'))
        (self.directory / asset['file']).write_bytes(data)
        asset.update(size=len(data), sha256=hashlib.sha256(data).hexdigest())
        with self.assertRaisesRegex(ValueError, 'IPK metadata'):
            signer.validate(self.directory, self.manifest)

    def test_signed_flag_required_for_each_apk(self):
        self.manifest['apk_signed'] = True
        with self.assertRaisesRegex(ValueError, 'Unsigned APK'):
            signer.validate(self.directory, self.manifest, signed=True)

    def test_signed_key_hash_checked(self):
        for asset in self.manifest['assets']:
            asset['signed'] = True
        self.manifest.update(apk_signed=True, signing_public_key_sha256='0' * 64)
        (self.directory / 'forkop-apk.pem').write_bytes(b'public-key')
        with self.assertRaisesRegex(ValueError, 'Public key'):
            signer.validate(self.directory, self.manifest, signed=True)

    def test_mismatched_uploaded_digest_rejected(self):
        asset = self.manifest['assets'][0]
        uploaded = dict(assets=[dict(name=asset['file'], size=asset['size'], digest='sha256:' + '0' * 64)])
        with self.assertRaisesRegex(ValueError, 'GitHub asset'):
            release.verify_uploaded(uploaded, self.directory, [asset['file']])

    def test_failed_build_stops_gate(self):
        with patch.object(release, 'gh', return_value=dict(headSha='a' * 40, status='completed', conclusion='failure')):
            with self.assertRaisesRegex(RuntimeError, 'Build failed'):
                release.wait_run('example/repo', 1, 'a' * 40, 1)

    def test_build_from_changed_main_rejected(self):
        with patch.object(release, 'gh', return_value=dict(headSha='b' * 40, status='completed', conclusion='success')):
            with self.assertRaisesRegex(ValueError, 'source changed'):
                release.wait_run('example/repo', 1, 'a' * 40, 1)

    def test_full_source_requires_review_matching_commit(self):
        review = self.directory / 'openwrt-sources'
        review.mkdir()
        (review / '0.0.73.txt').write_text('b' * 40)
        with patch.object(release, 'XRUST_FINALIZE', self.directory / 'finalize_release.py'), \
                self.assertRaisesRegex(ValueError, 'binary commit'):
            release.verify_openwrt_source('0.0.73', 'a' * 40)

    def test_draft_stops_before_signing(self):
        argv = ['release.py', '--rust', '0.0.74', '--draft-only']
        with patch.object(release.sys, 'argv', argv), patch.object(release, 'XRUST_FINALIZE'), \
                patch.object(release, 'Release') as factory:
            release.main()
            operation = factory.return_value
            operation.build.assert_called_once_with()
            operation.finalize.assert_not_called()
            operation.sync.assert_not_called()
        with patch.object(release.sys, 'argv', argv + ['--forkop', '3.2.9']), \
                patch.object(release.sys, 'stderr'), self.assertRaises(SystemExit):
            release.main()

    def test_paired_command_only_publishes_full(self):
        finalizer = self.directory / 'finalizer.py'
        finalizer.touch()
        operations = []

        def make_release(args, project, version):
            return SimpleNamespace(project=project, version=version, preflight=lambda: None,
                                   build=lambda: None, finalize=lambda: None,
                                   sync=lambda: operations.append((project, version)))

        argv = ['release.py', '--forkop', '3.2.0', '--rust', '0.0.54']
        with patch.object(release.sys, 'argv', argv), patch.object(release, 'XRUST_FINALIZE', finalizer), \
                patch.object(release, 'Release', side_effect=make_release):
            release.main()
        self.assertEqual(operations, [('rust-x', '0.0.54'), ('forkop', '3.2.0')])

    def test_lite_publication_is_disabled(self):
        with patch.object(release.sys, 'argv', ['release.py', '--lite', '3.2.0']), \
                patch.object(release.sys, 'stderr'), self.assertRaises(SystemExit) as exc:
            release.main()
        self.assertEqual(exc.exception.code, 2)

    def test_archived_lite_manifest_lookup_checks_the_exact_signed_revision(self):
        manifest = dict(schema=1, name='rust-x-lite', edition='lite', version='0.0.53',
                        package_revision=1, apk_signed=True, binary_source_commit='b' * 40)
        with patch.object(release, 'optional_public_json', return_value=manifest):
            self.assertEqual(release.archived_lite_core('0.0.53', 1), manifest)
            with self.assertRaisesRegex(ValueError, 'signed pin'):
                release.archived_lite_core('0.0.53', 2)

    def test_canary_version_order(self):
        self.assertLess(release.version_key('2.2.3-canary.2'), release.version_key('2.2.3-canary.10'))
        self.assertLess(release.version_key('2.2.3-canary.10'), release.version_key('2.2.3'))

    def test_draft_resume_uses_pinned_source_before_tag_exists(self):
        self.assertEqual(release.release_source_ref({'draft': True, 'target_commitish': 'a' * 40}), 'a' * 40)
        with self.assertRaisesRegex(ValueError, 'exact source commit'):
            release.release_source_ref({'draft': True, 'target_commitish': 'main'})
        self.assertEqual(release.release_source_ref({'draft': False, 'tag_name': '2.2.3-canary.1'}), '2.2.3-canary.1')

    def operation(self):
        return release.Release(SimpleNamespace(output=self.directory, ssh_key=Path('test-key'), timeout=1, resume=True, xrust_version=None), 'forkop', '2.2.3-canary.1')

    def forkop_draft(self, operation):
        return dict(isDraft=True, assets=[
            dict(name=f'{package}_{operation.version}.{extension}', size=100, state='uploaded')
            for package in signer.PACKAGES for extension in ('apk', 'ipk')])

    def test_incomplete_draft_watches_only_the_dispatch_response_run(self):
        operation = self.operation()
        operation.source = 'a' * 40
        operation.existing = {'draft': True}
        complete = self.forkop_draft(operation)
        partial = dict(isDraft=True, assets=complete['assets'][:-1])
        base = f'repos/{operation.repo}'
        responses = {
            f'{base}/git/matching-refs/tags/{operation.tag}': [],
            f'{base}/commits/main': {'sha': operation.source},
            f'{base}/actions/workflows/build.yml/dispatches': {'workflow_run_id': 318}
        }
        with patch.object(operation, 'current', side_effect=[partial, complete]), \
                patch.object(release, 'gh', side_effect=lambda action, path, *_: responses[path]) as api, \
                patch.object(release, 'wait_run') as wait:
            operation.build()
        wait.assert_called_once_with(operation.repo, 318, operation.source, 1)
        self.assertEqual(operation.saved_build()['run_id'], 318)
        self.assertIn('-F', api.call_args.args)
        self.assertIn(f'inputs[release_tag]={operation.tag}', api.call_args.args)
        self.assertIn('inputs[publish_release]=true', api.call_args.args)

    def test_resume_before_draft_exists_keeps_the_saved_source_and_run(self):
        operation = self.operation()
        operation.source = 'a' * 40
        operation.save_build(319)
        resumed = self.operation()
        base = f'repos/{operation.repo}'
        responses = {
            '--paginate': [[]],
            f'{base}/git/matching-refs/tags/{operation.tag}': [],
            'view': {'headSha': operation.source, 'status': 'in_progress'}
        }
        with patch.object(resumed, 'remote'), \
                patch.object(resumed, 'current', return_value=self.forkop_draft(resumed)), \
                patch.object(release, 'public_json', return_value={'version': '2.2.2'}), \
                patch.object(release, 'gh', side_effect=lambda action, path, *_: responses[path]), \
                patch.object(release, 'wait_run') as wait:
            resumed.preflight()
            resumed.build()
        self.assertEqual(resumed.source, operation.source)
        wait.assert_called_once_with(operation.repo, 319, operation.source, 1)

    def test_completed_draft_and_public_release_skip_build(self):
        operation = self.operation()
        operation.existing = {'draft': True}
        with patch.object(operation, 'current', return_value=self.forkop_draft(operation)) as present, \
                patch.object(release, 'gh') as api:
            operation.build()
            operation.existing = {'draft': False}
            operation.build()
        present.assert_called_once_with()
        api.assert_not_called()

    def test_old_incomplete_draft_builds_the_exact_draft_commit(self):
        operation = self.operation()
        operation.source = 'a' * 40
        operation.existing = {'draft': True}
        complete = self.forkop_draft(operation)
        partial = dict(isDraft=True, assets=[])
        base = f'repos/{operation.repo}'
        responses = {
            f'{base}/git/matching-refs/tags/{operation.tag}': [],
            f'{base}/commits/main': {'sha': 'b' * 40},
            'list': [
                {'databaseId': 320, 'headSha': operation.source, 'headBranch': 'another-release'},
                {'databaseId': 321, 'headSha': 'b' * 40, 'headBranch': operation.tag},
                {'databaseId': 322, 'headSha': operation.source, 'headBranch': operation.tag}
            ]
        }
        with patch.object(operation, 'current', side_effect=[partial, complete]), \
                patch.object(release, 'gh', side_effect=lambda action, path, *_: responses[path]), \
                patch.object(release, 'run') as command, patch.object(release, 'wait_run') as wait:
            operation.build()
        command.assert_called_once_with('gh', 'api', f'{base}/git/refs', '-f',
                                        'ref=refs/tags/' + operation.tag, '-f', 'sha=' + operation.source)
        wait.assert_called_once_with(operation.repo, 322, operation.source, 1)
        self.assertEqual(operation.saved_build()['run_id'], 322)

    def test_interruption_between_creating_a_tag_and_recording_its_run(self):
        operation = self.operation()
        operation.source = 'a' * 40
        operation.existing = None
        operation.save_build(None, pending_tag_push=True)
        base = f'repos/{operation.repo}'
        responses = {
            f'{base}/git/matching-refs/tags/{operation.tag}': [{'ref': 'refs/tags/' + operation.tag}],
            f'{base}/commits/{operation.tag}': {'sha': operation.source},
            'list': [{'databaseId': 323, 'headSha': operation.source, 'headBranch': operation.tag}]
        }
        with patch.object(operation, 'current', return_value=self.forkop_draft(operation)), \
                patch.object(release, 'gh', side_effect=lambda action, path, *_: responses[path]), \
                patch.object(release, 'run') as command, patch.object(release, 'wait_run') as wait:
            operation.build()
        command.assert_not_called()
        wait.assert_called_once_with(operation.repo, 323, operation.source, 1)
        self.assertEqual(operation.saved_build()['run_id'], 323)

    def test_native_draft_recovers_the_pin_from_its_original_source(self):
        operation = release.Release(self.operation().args, 'forkop', '3.0.4')
        operation.source = 'a' * 40
        base = f'repos/{operation.repo}'
        responses = {
            '--paginate': [[{'draft': True, 'tag_name': operation.tag, 'target_commitish': operation.source}]],
            f'{base}/commits/{operation.source}': {'sha': operation.source},
            f'{base}/git/matching-refs/tags/{operation.tag}': [],
            f'{base}/contents/forkop?ref={operation.source}': [{'name': 'xrust-pin'}],
            f'{base}/contents/forkop/xrust-pin?ref={operation.source}': {
                'content': base64.b64encode(b'0.0.46 2\n').decode()
            }
        }
        with patch.object(operation, 'remote'), \
                patch.object(release, 'public_json', return_value={'version': '3.0.3'}), \
                patch.object(release, 'gh', side_effect=lambda action, path, *_: responses[path]):
            operation.preflight()
        self.assertEqual((operation.xrust_version, operation.xrust_revision), ('0.0.46', 2))

    def test_xrust_draft_needs_all_packages_declared_by_its_manifest(self):
        operation = release.Release(self.operation().args, 'rust-x', '0.0.46')
        operation.source = 'a' * 40
        checksum = 'b' * 64
        assets = [dict(file=f'rust-x_0.0.46-{revision}_{arch}.{fmt}', size=123,
                       sha256=checksum, architecture=arch, format=fmt)
                  for arch in ('x86_64', 'aarch64_cortex-a53')
                  for fmt, revision in (('apk', 'r1'), ('ipk', '1'))]
        manifest = dict(version=operation.version, binary_source_commit=operation.source,
                        assets=assets)
        uploaded = [dict(name=asset['file'], size=123, digest='sha256:' + checksum) for asset in assets]
        draft = dict(isDraft=True, assets=[dict(name='openwrt-manifest.json', size=100), *uploaded[:-1]])
        with patch.object(release, 'run', return_value=json.dumps(manifest)):
            with self.assertRaisesRegex(ValueError, 'Inconsistent Xrust draft'):
                operation.draft_has_build_assets(draft)
            draft['assets'].append(uploaded[-1])
            self.assertTrue(operation.draft_has_build_assets(draft))
            draft['assets'].append(dict(name='xrust-stage-unfinished', size=1))
            self.assertFalse(operation.draft_has_build_assets(draft))
            draft['assets'].pop()
            uploaded[-1]['digest'] = 'sha256:' + 'c' * 64
            with self.assertRaisesRegex(ValueError, 'Inconsistent Xrust draft'):
                operation.draft_has_build_assets(draft)

    def test_interrupted_operator_upload_without_manifest_stops_rebuild(self):
        operation = release.Release(self.operation().args, 'rust-x', '0.0.46')
        draft = dict(isDraft=True, databaseId=123, assets=[dict(name='core.apk', size=12)])
        asset = dict(uploader=dict(login='operator'))
        rest = dict(draft=True, tag_name=operation.tag, assets=[asset])
        with patch.object(release, 'gh', return_value=rest):
            with self.assertRaisesRegex(ValueError, 'Inconsistent Xrust draft'):
                operation.draft_has_build_assets(draft)
            asset['uploader']['login'] = 'github-actions[bot]'
            self.assertFalse(operation.draft_has_build_assets(draft))

    def test_xrust_draft_with_branch_target_resumes_only_from_exact_tag(self):
        operation = release.Release(self.operation().args, 'rust-x', '0.0.63')
        operation.source = source = 'a' * 40
        operation.save_build(323)
        base = f'repos/{operation.repo}'
        tag_ref = f'refs/tags/{operation.tag}'
        refs_path = f'{base}/git/matching-refs/tags/{operation.tag}'
        responses = {
            '--paginate': [[{'draft': True, 'tag_name': operation.tag, 'target_commitish': 'main'}]],
            refs_path: [{'ref': tag_ref}],
            f'{base}/commits/{tag_ref}': {'sha': source},
            f'{base}/commits/{operation.tag}': {'sha': source},
        }
        with patch.object(operation, 'remote'), \
                patch.object(release, 'public_json', return_value={'version': '0.0.44'}), \
                patch.object(release, 'gh', side_effect=lambda action, path, *_: responses[path]):
            operation.preflight()
            self.assertEqual(operation.source, source)
            responses[refs_path] = [{'ref': tag_ref + '-other'}]
            with self.assertRaisesRegex(ValueError, 'exact source commit'):
                operation.preflight()

    def test_paired_xrust_release_updates_github_latest_and_preserves_mirror_latest(self):
        operation = release.Release(SimpleNamespace(
            forkop='3.0.0-canary.1', xrust_version='0.0.45', output=self.directory,
            ssh_key=Path('test-key'), timeout=1, resume=False), 'rust-x', '0.0.45')
        operation.source = 'a' * 40
        operation.directory.mkdir(parents=True)
        assets = [dict(file='core.' + fmt, size=10, sha256='a' * 64) for fmt in ('apk', 'ipk')]
        (operation.directory / 'openwrt-manifest.json').write_text(json.dumps({'assets': assets}))
        mirrored = [dict(asset, url='https://mirror.invalid/' + asset['file']) for asset in assets]
        archive_url = release.BASE + '/forkop/rust-x/releases/0.0.45/manifest.json'
        catalog_url = release.BASE + '/forkop/rust-x/releases.json'
        endpoints = {archive_url: {'assets': mirrored, 'binary_source_commit': operation.source},
                     catalog_url: {'releases': [{'version': operation.version, 'assets': mirrored}]}}
        files = ['core.apk', 'core.ipk', 'openwrt-manifest.json', 'forkop-apk.pem', 'SHA256SUMS']
        draft = dict(isDraft=True, databaseId=123, assets=[dict(name=n) for n in files])
        with patch.object(operation, 'current', return_value=draft), \
                patch.object(release, 'verify_uploaded') as uploaded, \
                patch.object(operation, 'verify_signatures'), patch.object(operation, 'remote') as remote, \
                patch.object(release, 'run') as commands, \
                patch.object(release, 'public_json', side_effect=endpoints.__getitem__) as query:
            with patch.object(release, 'verify_openwrt_source') as gate:
                operation.finalize()
                gate.assert_called_once_with(operation.version, operation.source)
            self.assertEqual(commands.call_args.args[-2:], ('--draft=false', '--latest=true'))
            uploaded.assert_called_once()
            draft['assets'].append(dict(name='xrust-stage-unfinished'))
            with patch.object(release, 'verify_openwrt_source'), self.assertRaisesRegex(ValueError, 'unexpected assets'):
                operation.finalize()
            draft['assets'].pop()
            with patch.object(release, 'verify_mirror_asset') as verify:
                operation.sync()
                self.assertEqual(verify.call_count, len(assets))
            self.assertNotIn('--latest', remote.call_args.args[0])
            self.assertEqual([call.args[0] for call in query.call_args_list], [archive_url, catalog_url])

            for incomplete in ([], mirrored[:1], [mirrored[0], mirrored[0]], mirrored + mirrored[:1]):
                with self.subTest(assets=incomplete), patch.object(release, 'verify_mirror_asset') as verify:
                    endpoints[archive_url]['assets'] = incomplete
                    endpoints[catalog_url]['releases'][0]['assets'] = incomplete
                    with self.assertRaisesRegex(ValueError, 'package list differs'):
                        operation.sync()
                    verify.assert_not_called()

    def test_xrust_pin_requires_complete_matching_mirror_assets(self):
        version = '0.0.44'
        data = b'fixture core archive'
        checksum = hashlib.sha256(data).hexdigest()
        manifest = dict(schema=1, name='rust-x', version=version, package_revision=1,
                        minimum_forkop_major=3, apk_signed=True, assets=[])
        uploaded = dict(tag_name='rust-x-v0.0.44', draft=False, prerelease=False, assets=[])
        for arch in ('x86_64', 'aarch64_cortex-a53', 'mipsel_24kc'):
            for fmt, revision in (('apk', 'r1'), ('ipk', '1')):
                name = f'rust-x_{version}-{revision}_{arch}.{fmt}'
                manifest['assets'].append(dict(name=name, file=name, format=fmt, architecture=arch,
                    version=f'{version}-{revision}', package='rust-x', size=len(data), sha256=checksum,
                    url=f'{release.BASE}/forkop/rust-x/releases/{version}/{name}'))
                uploaded['assets'].append(dict(name=name, size=len(data), digest='sha256:' + checksum))
        with patch.object(release, 'gh', return_value=uploaded), \
                patch.object(release, 'public_json', return_value=manifest), \
                patch.object(release.urllib.request, 'urlopen', side_effect=lambda *_a, **_kw: io.BytesIO(data)) as fetch_file:
            release.verify_xrust_pin(version, expected_revision=1)
            self.assertEqual([call.args[0] for call in fetch_file.call_args_list], [a['url'] for a in manifest['assets']])
            fetch_file.reset_mock()
            for missing in ({0, 1}, {2, 3}, {5}, {1, 2}):
                # Matching GitHub and mirror lists must still form complete pairs.
                assets = [a for i, a in enumerate(manifest['assets']) if i not in missing]
                github = [a for i, a in enumerate(uploaded['assets']) if i not in missing]
                with patch.dict(manifest, assets=assets), patch.dict(uploaded, assets=github), \
                        self.assertRaisesRegex(ValueError, 'Incomplete mirror archive'):
                    release.verify_xrust_pin(version)
            with patch.dict(manifest['assets'][0], file='other.apk'), self.assertRaisesRegex(ValueError, 'asset mismatch'):
                release.verify_xrust_pin(version)
            fetch_file.assert_not_called()
            with self.assertRaisesRegex(ValueError, 'Invalid mirror manifest'):
                release.verify_xrust_pin(version, expected_revision=2)
            fetch_file.side_effect = FileNotFoundError
            with self.assertRaises(FileNotFoundError):
                release.verify_xrust_pin(version)
            for corrupted in (data[:-1], data + b'extra', b'x' * len(data)):
                fetch_file.side_effect = lambda *_a, **_kw: io.BytesIO(corrupted)
                with self.assertRaisesRegex(ValueError, 'size or checksum'):
                    release.verify_xrust_pin(version)
            manifest.pop('minimum_forkop_major')
            with self.assertRaisesRegex(ValueError, 'Invalid mirror manifest'):
                release.verify_xrust_pin(version)
            manifest['minimum_forkop_major'] = 3
            manifest['assets'][0]['sha256'] = 'b' * 64
            with self.assertRaisesRegex(ValueError, 'asset mismatch'):
                release.verify_xrust_pin(version)
            manifest['assets'].pop(0)
            with self.assertRaisesRegex(ValueError, 'Incomplete mirror archive'):
                release.verify_xrust_pin(version)

    def test_public_release_cannot_be_resigned(self):
        operation = self.operation()
        with patch.object(operation, 'current', return_value={'isDraft': False}), patch.object(release, 'run') as mutate:
            with self.assertRaisesRegex(ValueError, 'public Forkop'):
                operation.finalize_forkop()
            mutate.assert_not_called()

    def test_unsigned_public_release_resume_cannot_modify_github(self):
        operation = self.operation()
        operation.source = 'a' * 40
        operation.directory.mkdir(parents=True)
        (operation.directory / 'forkop-manifest.json').write_text(json.dumps(self.manifest))
        for asset in self.manifest['assets']:
            (operation.directory / asset['file']).write_bytes((self.directory / asset['file']).read_bytes())
        with patch.object(operation, 'current', return_value={'isDraft': False}), patch.object(release, 'run') as commands:
            with self.assertRaisesRegex(ValueError, 'Unsigned APK'):
                operation.finalize()
            self.assertTrue(all(call.args[:3] == ('gh', 'release', 'download') for call in commands.call_args_list))

    def test_public_xrust_resume_checks_the_source_archive(self):
        args = SimpleNamespace(output=self.directory, ssh_key=Path('test-key'), timeout=1, resume=True)
        operation = release.Release(args, 'rust-x', '0.0.74')
        operation.source = 'a' * 40
        manifest = {'binary_source_commit': operation.source, 'assets': [], 'minimum_forkop_major': 3}
        with patch.object(operation, 'current', return_value={'isDraft': False}), \
                patch.object(release, 'run') as commands, \
                patch.object(release, 'load', return_value=SimpleNamespace(validate=lambda *_a, **_kw: manifest)), \
                patch.object(release, 'verify_uploaded'), patch.object(operation, 'verify_signatures') as signatures, \
                patch.object(release, 'verify_openwrt_source', side_effect=ValueError('OpenWrt source index')) as gate:
            with self.assertRaisesRegex(ValueError, 'OpenWrt source index'):
                operation.finalize()
            gate.assert_called_once_with(operation.version, operation.source)
            signatures.assert_not_called()
            gate.reset_mock(side_effect=True)
            operation.finalize()
            gate.assert_called_once_with(operation.version, operation.source)
            signatures.assert_called_once()
            self.assertTrue(all(call.args[:3] == ('gh', 'release', 'download') for call in commands.call_args_list))

    def stable_setup(self):
        root = self.directory / 'public'
        root.mkdir()
        (root / 'forkop-apk.pem').write_bytes(b'public-key')
        (self.directory / 'forkop-apk.pem').write_bytes(b'public-key')
        self.manifest.update(apk_signed=True, signing_public_key_sha256=hashlib.sha256(b'public-key').hexdigest())
        for asset in self.manifest['assets']:
            if asset['format'] == 'apk':
                asset['signed'] = True
        (self.directory / 'forkop-manifest.json').write_text(json.dumps(self.manifest))
        (self.directory / 'SHA256SUMS').write_text('')
        return root

    def test_stable_publisher_refuses_changed_existing_archive(self):
        root = self.stable_setup()
        archive_dir = root / 'updates/releases/2.2.3'
        archive_dir.mkdir(parents=True)
        (archive_dir / self.manifest['assets'][0]['file']).write_bytes(b'different-old-package')
        with patch('sys.argv', ['publisher', str(self.directory), '--root', str(root)]), patch.object(stable.subprocess, 'run') as commands:
            with self.assertRaisesRegex(ValueError, 'existing stable archive'):
                stable.main()
            self.assertEqual(commands.call_count, 1)  # signature check, no publication

    def test_stable_publisher_checks_result_and_updates_catalog(self):
        root = self.stable_setup()
        def command(args, **kwargs):
            if args[0] == '/usr/local/sbin/publish-forkop-feed':
                archive_dir = root / 'updates/releases/2.2.3'
                archive_dir.mkdir(parents=True)
                for asset in self.manifest['assets']:
                    (archive_dir / asset['file']).write_bytes((self.directory / asset['file']).read_bytes())
        with patch('sys.argv', ['publisher', str(self.directory), '--root', str(root)]), patch.object(stable.subprocess, 'run', side_effect=command) as commands:
            stable.main()
            self.assertIn('/usr/local/lib/forkop/write-release-catalog.py', commands.call_args.args[0])
        self.assertTrue((root / 'updates/releases/2.2.3/forkop-manifest.json').is_file())


if __name__ == '__main__':
    unittest.main()
