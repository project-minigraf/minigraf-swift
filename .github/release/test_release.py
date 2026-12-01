import json
from pathlib import Path
import subprocess
import sys
import unittest
import tomllib

import release as policy

SCRIPT = Path(__file__).with_name('release.py')


class VersionCLI(unittest.TestCase):
    def test_supported_versions_and_spellings(self):
        cases = {
            'v3.0.0-alpha': ('3.0.0a0', 'main'),
            'v3.0.0-alpha2': ('3.0.0a2', 'main'),
            'v3.0.0-beta': ('3.0.0b0', 'main'),
            'v3.0.0-beta2': ('3.0.0b2', 'main'),
            'v3.0.0-rc1': ('3.0.0rc1', 'main'),
            'v3.0.0-rc9': ('3.0.0rc9', 'main'),
            'v3.1.0': ('3.1.0', 'main'),
            'v2.0.13': ('2.0.13', 'v2.x'),
        }
        for tag, (pep440, branch) in cases.items():
            with self.subTest(tag=tag):
                result = subprocess.run([sys.executable, str(SCRIPT), 'version', tag],
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), {
                    'tag': tag, 'semver': tag[1:], 'pep440': pep440,
                    'major': int(tag[1]), 'branch': branch,
                    'prerelease': '-' in tag,
                })

    def test_rejects_unsupported_and_shell_values(self):
        for tag in ['v3.0.0-rc10', 'v3.0.0-alpha.1', 'v3.0.0-gamma', 'v4.0.0',
                    'v1.9.0', '3.0.0', '', 'v3.0.0;echo bad', '$(id)',
                    'v3.0.0\n', 'v3.0.0-alpha1', 'v3.0.0-beta0', 'v3.01.0']:
            with self.subTest(tag=tag):
                result = subprocess.run([sys.executable, str(SCRIPT), 'version', tag],
                                        capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(repr(tag), result.stderr)



class InvalidPayloads(unittest.TestCase):
    def test_non_string_versions_fail_with_offending_value(self):
        for value in [None, [], {}, 3]:
            with self.subTest(value=value), self.assertRaisesRegex(policy.ReleaseError, 'unsupported version'):
                policy.version(value)


class Routing(unittest.TestCase):
    def route(self, **kwargs):
        values = dict(tag='v3.0.0-alpha', event='workflow_dispatch',
                      workflow_ref='owner/repo/.github/workflows/release.yml@refs/heads/main',
                      default_branch='main', repository='owner/repo')
        values.update(kwargs)
        return policy.route(**values)

    def test_production_uses_default_workflow_and_no_alias(self):
        self.assertEqual(self.route()['source_branch'], 'main')
        self.assertEqual(self.route(tag='v2.0.13')['write_target'], 'v2.x')
        for changes in [dict(alias='v3'), dict(candidate='a' * 40),
                        dict(workflow_ref='owner/repo/.github/workflows/release.yml@refs/heads/v2.x')]:
            with self.subTest(changes=changes), self.assertRaises(policy.ReleaseError):
                self.route(**changes)

    def test_rehearsal_requires_manual_explicit_flag_and_candidate(self):
        plan = self.route(rehearsal=True, alias='v3', candidate='a' * 40,
                          workflow_ref='owner/repo/.github/workflows/release.yml@refs/heads/feature')
        self.assertEqual((plan['source_branch'], plan['write_target'], plan['alias']),
                         ('v3', 'v3', 'main -> v3'))
        for changes in [dict(event='repository_dispatch'), dict(candidate=''),
                        dict(candidate='v3'), dict(alias='../../main')]:
            values = dict(rehearsal=True, candidate='a' * 40)
            values.update(changes)
            with self.subTest(changes=changes), self.assertRaises(policy.ReleaseError):
                self.route(**values)
        self.assertEqual(self.route(tag='v2.0.12', rehearsal=True, alias='main')['alias'],
                         'v2.x -> main')


class ManifestFixtures(unittest.TestCase):
    def test_all_dependency_forms_preserve_other_keys(self):
        for dependency in ['"=2.0.12"', '{ version = "=2.0.12" }',
                           '{ version = "2", features = ["browser"] }',
                           '{ git = "https://example.org/core", rev = "abc" }',
                           '{ git = "https://example.org/core", rev = "abc", features = ["browser"], default-features = false, optional = true }',
                           '{ path = "../core", version = "2", package = "minigraf" }']:
            with self.subTest(dependency=dependency):
                manifest = '[package]\nname = "binding"\n[dependencies]\nminigraf = ' + dependency + '\nother = "1"\n'
                result = policy.convert_manifest(manifest, '3.0.0-alpha')
                before = tomllib.loads(manifest)['dependencies']['minigraf']
                kept = {} if isinstance(before, str) else {k: v for k, v in before.items()
                    if k not in {'version', 'git', 'rev', 'branch', 'tag', 'path', 'registry'}}
                self.assertEqual(tomllib.loads(result)['dependencies'],
                                 {'minigraf': dict(kept, version='=3.0.0-alpha'), 'other': '1'})

    def test_dependency_subtable_and_candidate_conversion(self):
        manifest = '[dependencies.minigraf]\ngit = "url"\nrev = "old"\nfeatures = ["browser"]\n[dependencies.other]\nversion = "1"\n'
        result = policy.convert_manifest(manifest, '3.0.0-alpha')
        self.assertEqual(tomllib.loads(result)['dependencies']['minigraf'],
                         {'version': '=3.0.0-alpha', 'features': ['browser']})
        result = policy.convert_manifest(result, '3.0.0-alpha', candidate='a' * 40,
                                         core_url='https://example.org/core')
        self.assertEqual(tomllib.loads(result)['dependencies']['minigraf'],
                         {'git': 'https://example.org/core', 'rev': 'a' * 40, 'features': ['browser']})

    def test_missing_duplicate_ambiguous_or_unparseable_fails(self):
        for manifest in ['[dependencies]\nother = "1"',
                         '[dependencies]\nminigraf = "2"\nminigraf = "3"',
                         '[dependencies]\nminigraf = { git = "url"',
                         '[dependencies]\nminigraf = 42',
                         '[dependencies]\nminigraf = "2"\n[dev-dependencies]\nminigraf = "2"']:
            with self.subTest(manifest=manifest), self.assertRaisesRegex(policy.ReleaseError, 'minigraf'):
                policy.convert_manifest(manifest, '3.0.0-alpha')


SOURCE = 'registry+https://github.com/rust-lang/crates.io-index'
CHECKSUM = 'a' * 64


def graph_fixture(features=('default',), declarations=None):
    return {'packages': [{'id': 'core-id', 'name': 'minigraf', 'version': '3.0.0-alpha',
                          'source': SOURCE, 'features': declarations or {'default': [], 'browser': ['wasm'], 'wasm': []}}],
            'resolve': {'nodes': [{'id': 'core-id', 'features': list(features)}]}}


def lock_fixture(version='3.0.0-alpha', source=SOURCE):
    fields = f'[[package]]\nname = "minigraf"\nversion = "{version}"\n'
    if source is not None:
        fields += f'source = "{source}"\n'
    if source == SOURCE:
        fields += f'checksum = "{CHECKSUM}"\n'
    return fields


class ProvenanceFixtures(unittest.TestCase):
    def check(self, manifest=None, lock=None, graph=None, **kwargs):
        return policy.provenance(manifest or '[dependencies]\nminigraf = "=3.0.0-alpha"',
                                 lock if lock is not None else lock_fixture(),
                                 graph or graph_fixture(), '3.0.0-alpha', **kwargs)

    def test_empty_default_is_a_resolved_feature(self):
        self.assertEqual(self.check(), {'kind': 'registry', 'version': '3.0.0-alpha',
                         'source': SOURCE, 'checksum': CHECKSUM, 'features': ['default']})

    def test_browser_closure_and_disabled_defaults(self):
        manifest = '[dependencies]\nminigraf = { version = "=3.0.0-alpha", features = ["browser"], default-features = false }'
        self.assertEqual(self.check(manifest=manifest, graph=graph_fixture(['browser', 'wasm']))['features'],
                         ['browser', 'wasm'])
        manifest = manifest.replace(', default-features = false', '')
        self.assertEqual(self.check(manifest=manifest, graph=graph_fixture(['browser', 'default', 'wasm']))['features'],
                         ['browser', 'default', 'wasm'])

    def test_wrong_version_source_duplicates_stale_graph_and_features_fail(self):
        fixtures = [dict(lock=lock_fixture('2.0.12')), dict(lock=lock_fixture(source='git+https://example.org/core#abc')),
                    dict(lock=lock_fixture(source=None)), dict(lock=lock_fixture() * 2), dict(lock=''),
                    dict(graph=graph_fixture([])), dict(graph=graph_fixture(['default', 'browser', 'wasm']))]
        graph = graph_fixture()
        graph['packages'][0]['version'] = '2.0.12'
        fixtures.append(dict(graph=graph))
        graph = graph_fixture()
        graph['packages'][0]['source'] = None
        fixtures.append(dict(graph=graph))
        fixtures.append(dict(manifest='[dependencies]\nminigraf = {version = "=3.0.0-alpha", git = "url"}'))
        fixtures.append(dict(manifest='[dependencies]\nminigraf = {version = "=3.0.0-alpha", features = ["browser"]}'))
        for fixture in fixtures:
            with self.subTest(fixture=fixture), self.assertRaisesRegex(policy.ReleaseError, 'minigraf'):
                self.check(**fixture)

    def test_candidate_records_real_version_and_exact_sha(self):
        sha = 'b' * 40
        source = f'git+https://example.org/core?rev={sha}#{sha}'
        graph = graph_fixture()
        graph['packages'][0].update(source=source, version='2.0.5')
        manifest = f'[dependencies]\nminigraf = {{git = "https://example.org/core", rev = "{sha}"}}'
        result = self.check(manifest=manifest, lock=lock_fixture('2.0.5', source), graph=graph, candidate=sha)
        self.assertEqual(result, {'kind': 'candidate', 'version': '2.0.5', 'source': source,
                                  'git_sha': sha, 'features': ['default']})
        with self.assertRaises(policy.ReleaseError):
            self.check(manifest=manifest, lock=lock_fixture('2.0.5', source), graph=graph, candidate='c' * 40)


class Channels(unittest.TestCase):
    def test_npm_whole_set_and_forward_only_repair(self):
        cases = [
            ('v2.0.13', {'root': {'latest': '2.0.12'}, 'native': {'latest': '2.0.12'}}, 'latest', ['native', 'root']),
            ('v2.0.13', {'root': {'latest': '3.0.0'}, 'native': {'latest': '3.0.0'}}, 'maintenance-v2', ['native', 'root']),
            ('v2.0.13', {'root': {'latest': '3.0.0'}, 'native': {'latest': '2.0.12'}}, 'maintenance-v2', ['native', 'root']),
            ('v3.0.0-alpha', {'root': {'next': '3.0.0-beta'}}, 'next', []),
            ('v3.0.0', {'root': {'latest': '2.0.13'}}, 'latest', ['root']),
            ('v3.0.0-alpha', {'root': {}}, 'next', ['root']),
        ]
        for tag, channels, expected, updates in cases:
            with self.subTest(tag=tag, channels=channels):
                decision = policy.npm_decision(tag, channels)
                self.assertEqual(decision['channel'], expected)
                self.assertEqual(decision['update'], updates)
        decision = policy.npm_decision('v2.0.13', cases[2][1])
        self.assertEqual(decision['disagreements'], {'latest': {'native': '2.0.12', 'root': '3.0.0'}})

    def test_missing_older_package_uses_holding_tag_without_moving_its_channel(self):
        cases = [
            ('v3.0.0-alpha', 'next', '3.0.0-beta', {}, 'release-3.0.0-alpha'),
            ('v3.0.0', 'latest', '3.1.0', {}, 'release-3.0.0'),
            ('v2.0.13', 'maintenance-v2', '2.0.14', {'latest': '3.0.0'}, 'release-2.0.13'),
        ]
        for tag, channel, newer, other, holding in cases:
            with self.subTest(tag=tag):
                channels = {'root': dict(other, **{channel: newer}), 'native': other.copy()}
                decision = policy.npm_decision(tag, channels)
                self.assertEqual(decision['channel'], channel)
                self.assertEqual(decision['update'], ['native'])
                self.assertEqual(decision.get('publish_tags'), {'root': holding, 'native': channel})
                self.assertEqual(channels['root'][channel], newer)

    def test_generated_npm_tags_are_not_semver_ranges_for_all_supported_spellings(self):
        suffixes = ['', '-alpha', '-beta'] + [f'-{label}{n}' for label, start in
                    [('alpha', 2), ('beta', 2), ('rc', 1)] for n in range(start, 10)]
        tags = set()
        for major in [2, 3]:
            for suffix in suffixes:
                tag = f'v{major}.12.34{suffix}'
                channels = {'root': {'latest': '4.0.0'}}
                decision = policy.npm_decision(tag, channels)
                tags.add(decision['channel'])
                channels['root'][decision['channel']] = '4.0.0'
                tags.update(policy.npm_decision(tag, channels).get('publish_tags', {}).values())
        self.assertEqual(len(tags), 59)
        npm = 'npm.cmd' if sys.platform == 'win32' else 'npm'
        root = subprocess.check_output([npm, 'root', '--global'], text=True).strip()
        script = '''
const semver = require(require.resolve('semver', {paths: [process.argv[1] + '/npm']}));
process.stdout.write(JSON.stringify(JSON.parse(process.argv[2]).map(tag => semver.validRange(tag))));
'''
        result = subprocess.check_output(['node', '-e', script, root, json.dumps(sorted(tags))], text=True)
        self.assertEqual(json.loads(result), [None] * 59)

    def test_serialized_competitors_reread_channels(self):
        for first, second, channel in [('v3.0.0-beta', 'v3.0.0-alpha', 'next'),
                                       ('v3.1.0', 'v3.0.0', 'latest')]:
            channels = {'root': {}, 'native': {}}
            decision = policy.npm_decision(first, channels)
            for name in decision['update']:
                channels[name][channel] = first[1:]
            self.assertEqual(policy.npm_decision(second, channels)['update'], [])

    def test_github_classification_repaired_without_assets(self):
        releases = [{'tag_name': 'v3.0.0', 'draft': False, 'prerelease': False}]
        self.assertEqual(policy.github_decision('v2.0.13', releases), {'prerelease': False, 'make_latest': 'false'})
        self.assertEqual(policy.github_decision('v3.0.0-alpha', []), {'prerelease': True, 'make_latest': 'false'})
        self.assertEqual(policy.github_decision('v3.0.0', []), {'prerelease': False, 'make_latest': 'true'})
        wrong_alpha = [{'tag_name': 'v3.0.0-alpha', 'draft': False, 'prerelease': False}]
        self.assertEqual(policy.github_decision('v2.0.13', wrong_alpha), {'prerelease': False, 'make_latest': 'true'})
        wrong_stable = [{'tag_name': 'v3.0.0', 'draft': False, 'prerelease': True}]
        self.assertEqual(policy.github_decision('v2.0.13', wrong_stable), {'prerelease': False, 'make_latest': 'false'})

    def test_github_same_major_retry_cannot_replace_a_newer_stable(self):
        for newer in ['v2.0.14', 'v2.1.0', 'v2.0.100']:
            with self.subTest(newer=newer):
                history = [dict(tag_name=newer, draft=False, prerelease=False),
                           dict(tag_name='v2.0.13', draft=False, prerelease=True)]
                self.assertEqual(policy.github_decision('v2.0.13', history),
                                 {'prerelease': False, 'make_latest': 'false'})
                self.assertEqual(policy.github_decision(newer, history),
                                 {'prerelease': False, 'make_latest': 'true'})
                history[0]['draft'] = True
                self.assertEqual(policy.github_decision('v2.0.13', history),
                                 {'prerelease': False, 'make_latest': 'true'})

    def test_github_ignores_non_version_tags_but_keeps_historical_and_newer_versions(self):
        releases = [{'tag_name': tag, 'draft': False, 'prerelease': False}
                    for tag in ['latest', 'nightly', 'source-v2.0.12', 'swift-v2.0.1', 'swift-1.2.1',
                                'v3', 'v1.2.0', '1.2.1', 'v2.0.12']]
        self.assertEqual(policy.github_decision('v2.0.13', releases),
                         {'prerelease': False, 'make_latest': 'true'})
        for tag in ['v3.0.0', '3.0.0', 'v4.0.0', '4.0.0+build.1']:
            with self.subTest(tag=tag):
                newer = {'tag_name': tag, 'draft': False, 'prerelease': True}
                self.assertEqual(policy.github_decision('v2.0.13', [*releases, newer]),
                                 {'prerelease': False, 'make_latest': 'false'})
                self.assertEqual(policy.github_decision('v2.0.13', [*releases, dict(newer, draft=True)]),
                                 {'prerelease': False, 'make_latest': 'true'})


class Recovery(unittest.TestCase):
    def setUp(self):
        self.identity = dict(schema=1, tag='v3.0.0-alpha', workflow_sha='a' * 40,
                             source_sha='b' * 40, prepared_sha='c' * 40, source_branch='main',
                             write_target='main', repository='owner/repo',
                             origin={'run_id': 123, 'attempt': 1}, rehearsal=False,
                             dependency={'kind': 'registry'},
                             artifacts={'core.zip': 'd' * 64})
        self.run = dict(id=123, run_attempt=1, event='workflow_dispatch', head_branch='main',
                        head_sha='a' * 40, path='.github/workflows/release.yml', workflow_id=5,
                        repository={'full_name': 'owner/repo', 'fork': False},
                        head_repository={'full_name': 'owner/repo', 'fork': False})
        self.artifact = dict(id=99, name='tested-v3.0.0-alpha-1', expired=False,
                             digest='sha256:' + 'e' * 64,
                             workflow_run={'id': 123, 'head_sha': 'a' * 40})
        self.jobs = [{'name': 'Seal tested release', 'conclusion': 'success', 'run_attempt': 1}]

    def test_identity_records_exact_source_dependency_artifacts_and_consumers(self):
        record = policy.identity_record(self.identity, {'one.whl': 'd' * 64}, {'linux': 'success'})
        self.assertEqual(record, dict(self.identity, artifacts={'one.whl': 'd' * 64}, consumers={'linux': 'success'}))
        for artifacts in [{}, {'../one.whl': 'd' * 64}, {'one.whl': 'bad'}]:
            with self.subTest(artifacts=artifacts), self.assertRaises(policy.ReleaseError):
                policy.identity_record(self.identity, artifacts, {'linux': 'success'})

    def test_authenticates_run_not_artifact_name(self):
        self.assertIsNone(policy.authenticate_origin(self.identity, self.run, self.artifact,
                                                     self.jobs, 'owner/repo', 'main', 5))
        for changes in [dict(event='pull_request'), dict(event='push'), dict(head_branch='feature'),
                        dict(head_sha='f' * 40), dict(workflow_id=6), dict(path='.github/workflows/ci.yml'),
                        dict(head_repository={'full_name': 'fork/repo', 'fork': True}),
                        dict(repository={'full_name': 'other/repo', 'fork': False})]:
            with self.subTest(changes=changes), self.assertRaisesRegex(policy.ReleaseError, 'recovery-conflict'):
                policy.authenticate_origin(self.identity, dict(self.run, **changes), self.artifact,
                                           self.jobs, 'owner/repo', 'main', 5)
        for artifact in [dict(self.artifact, expired=True),
                         dict(self.artifact, workflow_run={'id': 124, 'head_sha': 'a' * 40})]:
            with self.assertRaisesRegex(policy.ReleaseError, 'recovery-conflict'):
                policy.authenticate_origin(self.identity, self.run, artifact, self.jobs, 'owner/repo', 'main', 5)
        for jobs in [[], [dict(self.jobs[0], conclusion='skipped')], [dict(self.jobs[0], run_attempt=2)]]:
            with self.assertRaisesRegex(policy.ReleaseError, 'recovery-conflict'):
                policy.authenticate_origin(self.identity, self.run, self.artifact, jobs, 'owner/repo', 'main', 5)

    def test_only_original_matching_missing_items_can_be_uploaded(self):
        original = {'one.whl': 'a' * 64, 'two.whl': 'b' * 64}
        self.assertEqual(policy.reconcile(original, original, {'one.whl': 'a' * 64}), ['two.whl'])
        self.assertEqual(policy.reconcile(original, original, original), [])
        for available, published in [({}, {}), (dict(original, **{'two.whl': 'c' * 64}), {}),
                                     (original, {'one.whl': 'c' * 64}),
                                     (original, {'unknown.whl': 'd' * 64})]:
            with self.subTest(available=available, published=published), self.assertRaisesRegex(policy.ReleaseError, 'recovery-conflict'):
                policy.reconcile(original, available, published)

    def test_swift_tag_checksum_with_unuploaded_zip(self):
        original = {'minigraf-3.0.0-alpha.zip': 'a' * 64}
        self.assertEqual(policy.reconcile(original, original, {}, required={'minigraf-3.0.0-alpha.zip': 'a' * 64}),
                         ['minigraf-3.0.0-alpha.zip'])
        with self.assertRaisesRegex(policy.ReleaseError, 'minigraf-3.0.0-alpha.zip'):
            policy.reconcile(original, original, {}, required={'minigraf-3.0.0-alpha.zip': 'b' * 64})

    def test_resume_rejects_branch_or_pin_conflict(self):
        self.assertEqual(policy.resume_decision('c' * 40, True, True), 'resume')
        self.assertEqual(policy.resume_decision('', True, True), 'prepare')
        for contained, exact in [(False, True), (True, False)]:
            with self.assertRaises(policy.ReleaseError):
                policy.resume_decision('c' * 40, contained, exact)

    def test_summary_preserves_evidence_and_never_claims_unperformed_consumers(self):
        plan = dict(self.identity, rehearsal=True, alias='main -> v3', source_branch='v3',
                    write_target='v3', semver='3.0.0-alpha', pep440='3.0.0a0',
                    production_decision='resume', dependency={'kind': 'candidate', 'git_sha': 'f' * 40,
                    'version': '2.0.5', 'source': 'git+url', 'features': ['default']})
        summary = policy.rehearsal_summary(plan, {'linux': 'success', 'windows': 'failure'}, [], [])
        for expected in ['3.0.0a0', '3.0.0-alpha', 'main -> v3', '2.0.5', 'default',
                         'core.zip', 'windows: failure', 'Protected refs, tags, registries, releases and issues: unchanged',
                         'Pushed refs: []', 'Deleted refs: []']:
            self.assertIn(expected, summary)
        with self.assertRaises(policy.ReleaseError):
            policy.rehearsal_summary(plan, {}, ['rehearsal/x'], [])


if __name__ == '__main__':
    unittest.main()
