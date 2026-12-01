"""Release policy shared by the binding repositories (Python 3.11+, stdlib only)."""

import argparse
import json
import re
import tomllib

NPM_MAINTENANCE_TAG = 'maintenance-v{major}'


class ReleaseError(ValueError):
    pass


def version(tag):
    if not isinstance(tag, str):
        raise ReleaseError(f'unsupported version {tag!r}')
    match = re.fullmatch(r'v([23])\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
                         r'(?:-(alpha[2-9]?|beta[2-9]?|rc[1-9]))?', tag)
    if not match:
        raise ReleaseError(f'unsupported version {tag!r}')
    major = int(match[1])
    pep440 = '.'.join(match.group(1, 2, 3))
    suffix = match[4]
    if suffix:
        for label, spelling in [('alpha', 'a'), ('beta', 'b'), ('rc', 'rc')]:
            if suffix.startswith(label):
                pep440 += spelling + (suffix[len(label):] or '0')
                break
    return dict(tag=tag, semver=tag[1:], pep440=pep440, major=major,
                branch='main' if major == 3 else 'v2.x', prerelease=bool(suffix))


def validate_rehearsal(plan, event, alias, candidate):
    if event != 'workflow_dispatch':
        raise ReleaseError('rehearsal requires an explicit manual dispatch')
    if plan['major'] == 3 and not re.fullmatch('[0-9a-f]{40}', candidate):
        raise ReleaseError(f'candidate must be an exact core SHA: {candidate!r}')
    if plan['major'] == 2 and candidate:
        raise ReleaseError('2.x rehearsal uses the registry, not a candidate')
    if alias and (not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._/-]*', alias)
                  or '..' in alias or alias.endswith(('/', '.', '.lock'))):
        raise ReleaseError(f'invalid rehearsal branch {alias!r}')


def route(tag, event, workflow_ref, default_branch, repository,
          rehearsal=False, alias='', candidate=''):
    plan = version(tag)
    if event not in {'workflow_dispatch', 'repository_dispatch'}:
        raise ReleaseError(f'unsupported release event {event!r}')
    expected = f'{repository}/.github/workflows/release.yml@refs/heads/{default_branch}'
    if rehearsal:
        validate_rehearsal(plan, event, alias, candidate)
    elif workflow_ref != expected or alias or candidate:
        raise ReleaseError(f'production requires default workflow {expected!r}; '
                           f'got {workflow_ref!r}, alias={alias!r}, candidate={candidate!r}')
    branch = alias or plan['branch']
    return dict(plan, source_branch=branch, write_target=branch,
                alias=f"{plan['branch']} -> {branch}" if alias else '',
                rehearsal=rehearsal, candidate=candidate)


def dependency(manifest):
    try:
        document = tomllib.loads(manifest)
    except tomllib.TOMLDecodeError as error:
        raise ReleaseError(f'minigraf: unparseable manifest: {error}') from error
    found = []

    def visit(table):
        for key, value in table.items():
            if key in {'dependencies', 'dev-dependencies', 'build-dependencies'}:
                found.extend(v for k, v in value.items()
                             if k == 'minigraf' or isinstance(v, dict) and v.get('package') == 'minigraf')
            elif isinstance(value, dict):
                visit(value)

    visit(document)
    if len(found) != 1 or 'minigraf' not in document.get('dependencies', {}):
        raise ReleaseError('minigraf: expected exactly one direct [dependencies] declaration')
    value = found[0]
    if isinstance(value, str):
        return {'version': value}
    if not isinstance(value, dict):
        raise ReleaseError('minigraf: dependency must be a string or table')
    return value


def toml_value(value):
    if isinstance(value, (str, bool, int, float, list)):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, dict):
        return '{ ' + ', '.join(f'{json.dumps(k)} = {toml_value(v)}' for k, v in value.items()) + ' }'
    raise ReleaseError(f'minigraf: unsupported dependency value {value!r}')


def convert_manifest(manifest, semver, candidate='', core_url=''):
    version('v' + semver)
    old = dependency(manifest)
    kept = {k: v for k, v in old.items()
            if k not in {'version', 'git', 'rev', 'branch', 'tag', 'path', 'registry'}}
    if candidate:
        if not re.fullmatch('[0-9a-f]{40}', candidate) or not core_url:
            raise ReleaseError(f'minigraf: invalid candidate {candidate!r}')
        new = dict(kept, git=core_url, rev=candidate)
    else:
        new = dict(kept, version='=' + semver)
    subtable = re.search(r'(?m)^\[dependencies\.minigraf\]\s*\n', manifest)
    if subtable:
        end = re.search(r'(?m)^\[', manifest[subtable.end():])
        stop = subtable.end() + end.start() if end else len(manifest)
        body = ''.join(f'{json.dumps(k)} = {toml_value(v)}\n' for k, v in new.items())
        result = manifest[:subtable.end()] + body + manifest[stop:]
    else:
        # Parse candidate spans so braces, comments and quoted strings need no second TOML parser.
        start = re.search(r'(?m)^minigraf\s*=', manifest)
        if not start:
            raise ReleaseError('minigraf: cannot locate dependency assignment')
        stop = start.end()
        for line in manifest[start.end():].splitlines(keepends=True):
            stop += len(line)
            try:
                tomllib.loads(manifest[start.start():stop])
                break
            except tomllib.TOMLDecodeError:
                continue
        result = manifest[:start.start()] + 'minigraf = ' + toml_value(new) + '\n' + manifest[stop:]
    before, after = tomllib.loads(manifest), tomllib.loads(result)
    before['dependencies']['minigraf'] = new
    if before != after:
        raise ReleaseError('minigraf: conversion changed unrelated manifest content')
    return result


def feature_closure(declaration, definitions):
    pending = list(declaration.get('features', []))
    if declaration.get('default-features', True) and 'default' in definitions:
        pending.append('default')
    enabled = set()
    while pending:
        feature = pending.pop()
        if feature in enabled:
            continue
        if feature not in definitions:
            raise ReleaseError(f'minigraf: requested feature {feature!r} is not declared')
        enabled.add(feature)
        pending.extend(item for item in definitions[feature]
                       if not item.startswith('dep:') and '/' not in item)
    return sorted(enabled)


CRATES_IO = 'registry+https://github.com/rust-lang/crates.io-index'


def resolved_identity(declaration, package, semver, candidate):
    source = package.get('source')
    result = dict(version=package['version'], source=source)
    if candidate:
        expected = f"git+{declaration.get('git')}?rev={candidate}#{candidate}"
        if declaration.get('rev') != candidate or source != expected:
            raise ReleaseError(f'minigraf: expected candidate {candidate}, got {source!r}')
        result.update(kind='candidate', git_sha=candidate)
    else:
        forbidden = {'git', 'rev', 'branch', 'tag', 'path', 'registry'} & declaration.keys()
        if forbidden:
            raise ReleaseError(f'minigraf: expected crates.io declaration, got {declaration!r}')
        if semver is not None and declaration.get('version') != '=' + semver:
            raise ReleaseError(f'minigraf: manifest is not exactly crates.io ={semver}')
        if source != CRATES_IO or (semver is not None and package['version'] != semver):
            raise ReleaseError(f'minigraf: expected crates.io {semver}, got {package!r}')
        if not re.fullmatch('[0-9a-f]{64}', package.get('checksum', '')):
            raise ReleaseError('minigraf: missing registry checksum')
        result.update(kind='registry', checksum=package['checksum'])
    return result


def provenance(manifest, lock, metadata, semver, candidate=''):
    declaration = dependency(manifest)
    try:
        packages = [p for p in tomllib.loads(lock).get('package', []) if p['name'] == 'minigraf']
        graph = [p for p in metadata['packages'] if p['name'] == 'minigraf']
        if len(packages) != 1 or len(graph) != 1:
            raise ReleaseError('minigraf: expected exactly one package in lockfile and graph')
        package, resolved = packages[0], graph[0]
        source = package.get('source')
        if (source, package['version']) != (resolved.get('source'), resolved['version']):
            raise ReleaseError('minigraf: stale lockfile disagrees with resolved graph')
        result = resolved_identity(declaration, package, semver, candidate)
        nodes = [node for node in metadata['resolve']['nodes'] if node['id'] == resolved['id']]
        expected = feature_closure(declaration, resolved['features'])
        if len(nodes) != 1 or sorted(nodes[0]['features']) != expected:
            raise ReleaseError(f'minigraf: expected resolved features {expected!r}, got {nodes!r}')
        result['features'] = expected
        return result
    except (KeyError, TypeError, tomllib.TOMLDecodeError) as error:
        raise ReleaseError(f'minigraf: invalid provenance evidence: {error}') from error


def semver_key(value):
    match = re.fullmatch(r'v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
                         r'(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?', value)
    if not match:
        raise ReleaseError(f'invalid registry version {value!r}')
    identifiers = tuple((0, int(x)) if x.isdigit() else (1, x)
                        for x in (match[4] or '').split('.'))
    return (int(match[1]), int(match[2]), int(match[3]), not bool(match[4]), identifiers)


def npm_decision(tag, channels):
    release = version(tag)
    if not channels:
        raise ReleaseError('npm: empty package set')
    latest_major = max((semver_key(tags['latest'])[0] for tags in channels.values() if 'latest' in tags), default=0)
    channel = 'next' if release['prerelease'] else (
        NPM_MAINTENANCE_TAG.format(major=release['major']) if release['major'] < latest_major else 'latest')
    update = sorted(name for name, tags in channels.items()
                    if channel not in tags or semver_key(tags[channel]) < semver_key(release['semver']))
    publish_tags = {name: f"release-{release['semver']}"
                    if channel in tags and semver_key(tags[channel]) > semver_key(release['semver']) else channel
                    for name, tags in channels.items()}
    disagreements = {}
    for key in sorted({key for tags in channels.values() for key in tags}):
        values = {name: tags.get(key) for name, tags in sorted(channels.items())}
        if len(set(values.values())) > 1:
            disagreements[key] = values
    return dict(channel=channel, update=update, publish_tags=publish_tags, disagreements=disagreements)


def github_decision(tag, releases):
    release = version(tag)
    highest = (0, 0, 0)
    for item in releases:
        if item['draft']:
            continue
        try:
            key = semver_key(item['tag_name'])
        except ReleaseError:
            continue
        if key[3]:
            highest = max(highest, key[:3])
    latest = not release['prerelease'] and semver_key(tag)[:3] >= highest
    return dict(prerelease=release['prerelease'], make_latest='true' if latest else 'false')


def identity_record(plan, artifacts, consumers):
    if not artifacts:
        raise ReleaseError('release identity has no tested artifacts')
    for name, digest in artifacts.items():
        if (not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]*', name)
                or not re.fullmatch('[0-9a-f]{64}', digest)):
            raise ReleaseError(f'invalid release artifact identity {name!r}: {digest!r}')
    return dict(plan, schema=1, artifacts=dict(sorted(artifacts.items())), consumers=dict(sorted(consumers.items())))


def authenticate_origin(identity, run, artifact, jobs, repository, default_branch, workflow_id):
    origin = identity['origin']
    expected = dict(id=origin['run_id'], head_branch=default_branch,
                    head_sha=identity['workflow_sha'], path='.github/workflows/release.yml',
                    workflow_id=workflow_id)
    valid = (identity['repository'] == repository and not identity['rehearsal']
             and run['event'] in {'repository_dispatch', 'workflow_dispatch'}
             and all(run.get(key) == value for key, value in expected.items()))
    for key in ['repository', 'head_repository']:
        valid = valid and run[key]['full_name'] == repository and not run[key]['fork']
    valid = (valid and not artifact['expired']
             and artifact['workflow_run']['id'] == origin['run_id']
             and artifact['workflow_run']['head_sha'] == identity['workflow_sha']
             and any(job['name'] == 'Seal tested release' and job['conclusion'] == 'success'
                     and job['run_attempt'] == origin['attempt'] for job in jobs))
    if not valid:
        raise ReleaseError(f"recovery-conflict: unauthenticated original run/artifact for {identity['tag']}")


def resume_decision(tag_sha, contained, exact_pin):
    if not tag_sha:
        return 'prepare'
    if not contained or not exact_pin:
        raise ReleaseError(f'recovery-conflict: tag {tag_sha} is not contained in the source branch with the exact pin')
    return 'resume'


def reconcile(original, available, published, required=None):
    if not original:
        raise ReleaseError('recovery-conflict: original artifact evidence unavailable')
    for name, digest in original.items():
        if available.get(name) != digest:
            raise ReleaseError(f'recovery-conflict: original artifact {name} unavailable or changed')
    for name, digest in dict(published, **(required or {})).items():
        if original.get(name) != digest:
            raise ReleaseError(f'recovery-conflict: public item {name} differs from tested artifact')
    # Check both maps independently when a public tag and registry describe the same asset.
    for name, digest in published.items():
        if original.get(name) != digest:
            raise ReleaseError(f'recovery-conflict: published item {name} has conflicting digest')
    return sorted(original.keys() - published.keys())


def rehearsal_summary(identity, consumers, pushed, deleted):
    if not identity['rehearsal'] or sorted(pushed) != sorted(deleted):
        raise ReleaseError(f'rehearsal has undeleted refs: {sorted(set(pushed) - set(deleted))}')
    fields = ['workflow_sha', 'source_branch', 'alias', 'source_sha', 'prepared_sha',
              'write_target', 'tag', 'semver', 'pep440', 'production_decision', 'dependency', 'artifacts']
    lines = ['## Rehearsal evidence']
    lines.extend(f'- {key}: {json.dumps(identity.get(key), sort_keys=True)}' for key in fields)
    if 'wasi_core_sha' in identity:
        lines.append(f"- WASI core SHA: {identity['wasi_core_sha']}")
    lines.extend(f'- Consumer {leg}: {result}' for leg, result in sorted(consumers.items()))
    lines.extend(['- Protected refs, tags, registries, releases and issues: unchanged',
                  f'- Pushed refs: {json.dumps(pushed)}', f'- Deleted refs: {json.dumps(deleted)}'])
    return '\n'.join(lines) + '\n'


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('command', choices=['version'])
    parser.add_argument('tag')
    args = parser.parse_args()
    try:
        print(json.dumps(version(args.tag)))
    except ReleaseError as error:
        parser.exit(1, f'{error}\n')
