import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError, URLError
import zipfile

import release
import storage


class RegistryReads(unittest.TestCase):
    def test_only_404_is_absence(self):
        for status in [401, 403, 429, 500, 503]:
            with self.subTest(status=status), patch('urllib.request.urlopen', side_effect=HTTPError('https://pypi.org/x', status, 'error', {}, None)):
                with self.assertRaisesRegex(release.ReleaseError, str(status)):
                    storage.read_json('https://pypi.org/x', absent_ok=True)
        with patch('urllib.request.urlopen', side_effect=HTTPError('https://pypi.org/x', 404, 'missing', {}, None)):
            self.assertIsNone(storage.read_json('https://pypi.org/x', absent_ok=True))
        with patch('urllib.request.urlopen', side_effect=URLError('network unavailable')):
            with self.assertRaises(release.ReleaseError):
                storage.read_json('https://pypi.org/x', absent_ok=True)

    def test_malformed_or_partial_response_is_not_absence(self):
        for body in [b'{', b'', b'null']:
            with self.subTest(body=body), patch('urllib.request.urlopen', return_value=io.BytesIO(body)):
                with self.assertRaises(release.ReleaseError):
                    storage.read_json('https://pypi.org/x', absent_ok=True)

    def test_missing_branch_is_named_without_fallback(self):
        with patch('urllib.request.urlopen', side_effect=HTTPError('url', 404, 'missing', {}, None)):
            with self.assertRaisesRegex(release.ReleaseError, 'v2.x'):
                storage.branch_sha('owner/repo', 'v2.x')

    def test_pypi_reconciliation_reads_filename_digest_and_yank(self):
        payload = {'urls': [{'filename': 'one.whl', 'digests': {'sha256': 'a' * 64}, 'yanked': False}]}
        with patch('urllib.request.urlopen', return_value=io.BytesIO(json.dumps(payload).encode())):
            self.assertEqual(storage.pypi_files('minigraf', '3.0.0a0'), {'one.whl': 'a' * 64})
        payload['urls'][0]['yanked'] = True
        with patch('urllib.request.urlopen', return_value=io.BytesIO(json.dumps(payload).encode())):
            with self.assertRaisesRegex(release.ReleaseError, 'one.whl'):
                storage.pypi_files('minigraf', '3.0.0a0')


class ArtifactFiles(unittest.TestCase):
    def test_zip_traversal_duplicate_and_symlink_are_rejected(self):
        for name in ['../outside', '/absolute', 'safe/../../outside', 'C:/outside', 'a\\b']:
            with tempfile.TemporaryDirectory() as tmp:
                archive = Path(tmp) / 'archive.zip'
                with zipfile.ZipFile(archive, 'w') as out:
                    out.writestr(name, b'bad')
                with self.subTest(name=name), self.assertRaises(release.ReleaseError):
                    storage.extract(archive, Path(tmp) / 'out')
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / 'archive.zip'
            with zipfile.ZipFile(archive, 'w') as out:
                info = zipfile.ZipInfo('link')
                info.external_attr = 0o120777 << 16
                out.writestr(info, '../outside')
            with self.assertRaises(release.ReleaseError):
                storage.extract(archive, Path(tmp) / 'out')

    def test_digests_are_file_bytes_and_identity_is_canonical(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'one.whl').write_bytes(b'abc')
            self.assertEqual(storage.digests(root, '*.whl'),
                             {'one.whl': 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'})
            storage.write_json(root / 'identity.json', {'b': 2, 'a': 1})
            self.assertEqual((root / 'identity.json').read_text(), '{\n  "a": 1,\n  "b": 2\n}\n')


class SourceDigests(unittest.TestCase):
    def test_only_git_eol_conversion_is_ignored_and_artifacts_stay_byte_exact(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'Cargo.lock'
            path.write_bytes(b'abc\n')
            expected = 'edeaaff3f1774ad2888673770c6d64097e391bc362d7d6fb34982ddf0efd18cb'
            self.assertEqual(storage.text_sha256(path), expected)
            path.write_bytes(b'abc\r\n')
            self.assertEqual(storage.text_sha256(path), expected)
            self.assertNotEqual(storage.sha256(path), expected)
            for changed in [b'abc', b'abc\r', b'abc \n', b'abc\n\n', b'abd\n']:
                path.write_bytes(changed)
                self.assertNotEqual(storage.text_sha256(path), expected)


if __name__ == '__main__':
    unittest.main()
