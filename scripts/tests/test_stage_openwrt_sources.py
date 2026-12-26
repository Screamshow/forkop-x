import hashlib
import io
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

with patch.object(sys, 'path', [str(Path(__file__).resolve().parents[1]), *sys.path]):
    import stage_openwrt_sources as stage

release = stage.release


class Stage(unittest.TestCase):
    def setUp(self):
        names = [release.openwrt_source_name(f'0.0.{i}') for i in range(73, 0, -1)]
        checks = {name: 'b' * 64 for name in names}
        checks.update(release.OPENWRT_SOURCE_73_HASHES)
        self.sums = ''.join(f'{sha}  {name}\n' for name, sha in checks.items()).encode()
        options = ''.join(f'<option value="{name}">0.0.{i}</option>'
                          for i, name in zip(range(73, 0, -1), names))
        self.html = f'<select id="version">{options}</select><a id="download" href="{names[0]}">Download</a>'

    def test_build_manifest_without_name(self):
        data = dict(version='0.0.74', binary_source_commit='c' * 40, assets=[dict(package='rust-x')])
        self.assertEqual(stage.identity(data), ('0.0.74', 'c' * 40))
        for change in (dict(edition='lite'), dict(assets=[]), dict(binary_source_commit='local-dirty'),
                       dict(assets=[dict(package='rust-x-lite')])):
            with self.assertRaises(ValueError):
                stage.identity({**data, **change})

    def test_append_once(self):
        html, sums = stage.update(self.html, self.sums, '0.0.74', 'a' * 64)
        self.assertTrue(sums.startswith(self.sums))
        self.assertEqual(stage.catalog(html.decode(), sums).download, 'xrust-openwrt-0.0.74.tar.gz')
        for v in ('0.0.74', '0.0.72'):
            with self.assertRaises(ValueError):
                stage.update(html.decode(), sums, v, 'a' * 64)
        next_html, next_sums = stage.update(html.decode(), sums, '0.0.75', 'c' * 64)
        self.assertTrue(next_sums.startswith(sums))
        index, checks = release.openwrt_source_catalog(next_html.decode(), next_sums, '0.0.74')
        self.assertEqual(index.download, release.openwrt_source_name('0.0.75'))
        self.assertEqual(checks[release.openwrt_source_name('0.0.74')], 'a' * 64)

    def test_prepare_validates_archive_before_writing(self):
        with tempfile.TemporaryDirectory() as work:
            base = Path(work)
            out = base / 'staged'
            archive = base / 'archive.tar.gz'
            review = base / '0.0.74.txt'
            commit = 'a' * 40
            notice = b'reviewed notice'
            packaging = b'reviewed packaging'
            script = 'scripts/package_openwrt.py'
            review.write_text(f'{commit}\nREADME.md sha256={hashlib.sha256(notice).hexdigest()}\n{script}\n')
            review.with_suffix('.README.md').write_bytes(notice)
            (base / 'index.html').write_bytes(self.html.encode())
            (base / 'SHA256SUMS').write_bytes(self.sums)

            def prepare(**extra):
                files = {script: packaging, 'README.md': notice, **extra}
                with tarfile.open(archive, 'w:gz') as tar:
                    for name, data in files.items():
                        member = tarfile.TarInfo(name)
                        member.size = len(data)
                        tar.addfile(member, io.BytesIO(data))
                    directory = tarfile.TarInfo('vendor/blake3/c')
                    directory.type = tarfile.DIRTYPE
                    tar.addfile(directory)
                stage.prepare(base, out, '0.0.74', archive, review, commit, hashlib.sha256(packaging).hexdigest())

            for change in ({'README.md': b'changed'}, {script: b'changed'}, {'extra': b'unreviewed'}):
                with self.subTest(change=change), self.assertRaises(ValueError):
                    prepare(**change)
                self.assertFalse(out.exists())
            prepare()
            name = release.openwrt_source_name('0.0.74')
            self.assertEqual((out / name).read_bytes(), archive.read_bytes())
            index, checks = release.openwrt_source_catalog((out / 'index.html').read_text(), (out / 'SHA256SUMS').read_bytes())
            self.assertEqual(index.download, name)
            self.assertEqual(checks[name], release.digest(archive))
            before = {path.name: path.read_bytes() for path in out.iterdir()}
            with self.assertRaises(FileExistsError):
                prepare()
            self.assertEqual(before, {path.name: path.read_bytes() for path in out.iterdir()})

    def test_reject_incomplete_or_changed_history(self):
        for sums in (self.sums.split(b'\n', 1)[1], self.sums + self.sums,
                     self.sums.replace(b'814c9f25', b'014c9f25')):
            with self.assertRaises(ValueError):
                stage.update(self.html, sums, '0.0.74', 'a' * 64)


if __name__ == '__main__':
    unittest.main()
