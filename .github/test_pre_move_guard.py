import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent / 'release'))
import release


class PreMoveGuard(unittest.TestCase):
    def setUp(self):
        import pre_move_guard
        self.guard = pre_move_guard
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.output = self.root / 'output'
        self.event = self.root / 'event.json'
        self.env = {
            'GITHUB_EVENT_PATH': str(self.event),
            'GITHUB_EVENT_NAME': 'workflow_dispatch',
            'GITHUB_REPOSITORY': 'owner/binding',
            'GITHUB_WORKFLOW_REF': 'owner/binding/.github/workflows/release.yml@refs/heads/main',
            'GITHUB_OUTPUT': str(self.output),
        }

    def run_guard(self, tag='v2.0.13', *, event='workflow_dispatch', ref='main',
                  default='main', extra=None, pre_move_only=False, api_error=None):
        self.env['GITHUB_EVENT_NAME'] = event
        git_ref = 'refs/' + ref if ref.startswith('tags/') else 'refs/heads/' + ref
        self.env['GITHUB_WORKFLOW_REF'] = 'owner/binding/.github/workflows/release.yml@' + git_ref
        payload = dict(version=tag, **(extra or {}))
        self.event.write_text(json.dumps({'inputs' if event == 'workflow_dispatch' else 'client_payload': payload,
                                         'repository': {'default_branch': 'stale'}}))
        result = subprocess.CompletedProcess([], 0, json.dumps({'default_branch': default}), '')
        with patch.dict(os.environ, self.env), patch('subprocess.run', return_value=result, side_effect=api_error):
            self.guard.main(pre_move_only=pre_move_only)

    def test_supported_2x_emits_only_validated_version(self):
        for event in ['workflow_dispatch', 'repository_dispatch']:
            for tag in ['v2.0.13', 'v2.0.0-alpha', 'v2.0.0-alpha2', 'v2.0.0-beta', 'v2.0.0-beta9', 'v2.0.0-rc1', 'v2.0.0-rc9']:
                with self.subTest(event=event, tag=tag):
                    self.output.unlink(missing_ok=True)
                    self.run_guard(tag, event=event)
                    self.assertEqual(self.output.read_text(), f'tag={tag}\nsemver={tag[1:]}\n')

    def test_3x_requires_branch_move_even_with_rehearsal_input(self):
        for event in ['workflow_dispatch', 'repository_dispatch']:
            for tag in ['v3.0.0-alpha', 'v3.0.0-alpha2', 'v3.0.0-beta', 'v3.0.0-beta2', 'v3.0.0-rc1', 'v3.0.0-rc9', 'v3.1.0']:
                with self.subTest(event=event, tag=tag):
                    with self.assertRaisesRegex(release.ReleaseError, '#937') as error:
                        self.run_guard(tag, event=event, extra={'rehearsal': True})
                    self.assertIn(tag, str(error.exception))
                    self.assertFalse(self.output.exists())

    def test_invalid_version_fails_before_repository_lookup(self):
        for tag in ['v3.0.0-rc10', 'v3.0.0-alpha.1', 'v3.0.0-gamma', 'v4.0.0', 'v1.9.0', '3.0.0', '', None, 2, 'v2.0.13\nother=bad', 'v2.0.13; touch /tmp/guard-bug', '$(touch /tmp/guard-bug)', 'v2.01.0']:
            with self.subTest(tag=tag):
                with self.assertRaisesRegex(release.ReleaseError, 'unsupported version'):
                    self.run_guard(tag, api_error=AssertionError('version must precede API'))
                self.assertFalse(self.output.exists())

    def test_non_default_branch_or_tag_cannot_publish(self):
        for ref in ['v2.x', 'v3', 'feature', 'tags/v2.0.13']:
            with self.subTest(ref=ref):
                with self.assertRaisesRegex(release.ReleaseError, 'default') as error:
                    self.run_guard(ref=ref, extra={'rehearsal': True, 'source_alias': 'main'})
                self.assertIn(ref, str(error.exception))
                self.assertFalse(self.output.exists())

    def test_live_default_overrides_event_metadata(self):
        with self.assertRaisesRegex(release.ReleaseError, 'trunk'):
            self.run_guard(default='trunk')
        self.run_guard(ref='trunk', default='trunk')
        self.assertEqual(self.output.read_text(), 'tag=v2.0.13\nsemver=2.0.13\n')

    def test_repository_lookup_failure_does_not_allow_release(self):
        for failure in [subprocess.CalledProcessError(1, ['gh', 'api']), OSError('offline')]:
            with self.subTest(failure=failure):
                with self.assertRaisesRegex(release.ReleaseError, 'owner/binding'):
                    self.run_guard(api_error=failure)
                self.assertFalse(self.output.exists())
        for default in ['', None, 2]:
            with self.subTest(default=default):
                with self.assertRaisesRegex(release.ReleaseError, 'default'):
                    self.run_guard(default=default)
                self.assertFalse(self.output.exists())

    def test_missing_event_version_has_no_fallback(self):
        self.event.write_text(json.dumps({'client_payload': {}, 'inputs': {'version': 'v2.0.13'}}))
        self.env['GITHUB_EVENT_NAME'] = 'repository_dispatch'
        with patch.dict(os.environ, self.env), self.assertRaisesRegex(release.ReleaseError, 'unsupported version'):
            self.guard.main()
        self.assertFalse(self.output.exists())

    def test_stale_main_only_checks_version_without_repository_lookup(self):
        self.run_guard(pre_move_only=True, api_error=AssertionError('no default guard on stale main'))
        self.assertEqual(self.output.read_text(), 'tag=v2.0.13\nsemver=2.0.13\n')
        with self.assertRaisesRegex(release.ReleaseError, '#937'):
            self.run_guard('v3.0.0-alpha', pre_move_only=True)


if __name__ == '__main__':
    unittest.main()
