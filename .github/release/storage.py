"""Release process and evidence helpers."""

import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile

from release import ReleaseError


def run(args, cwd=None, **kwargs):
    if sys.platform == 'win32':
        tool = os.fspath(args[0])
        if os.path.dirname(tool) and cwd is not None:
            tool = os.path.abspath(os.path.join(cwd, tool))
        executable = shutil.which(tool, path=kwargs.get('env', os.environ).get('PATH'))
        if executable is None:
            raise ReleaseError(f'executable not found on PATH: {tool}')
        args = [executable, *args[1:]]
    return subprocess.run(args, cwd=cwd, **kwargs)


def read_bytes(url, absent_ok=False):
    request = urllib.request.Request(url, headers={'User-Agent': 'minigraf-binding-release',
                                                  'Cache-Control': 'no-cache'})
    if urllib.parse.urlsplit(url).netloc == 'api.github.com':
        request.add_header('Accept', 'application/vnd.github+json')
        request.add_header('X-GitHub-Api-Version', '2022-11-28')
        if os.environ.get('GH_TOKEN'):
            request.add_unredirected_header('Authorization', 'Bearer ' + os.environ['GH_TOKEN'])
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            if getattr(response, 'status', 200) != 200:
                raise ReleaseError(f'GET {url}: incomplete response {response.status}')
            return response.read()
    except urllib.error.HTTPError as error:
        error.close()
        if error.code == 404 and absent_ok:
            return None
        raise ReleaseError(f'GET {url}: HTTP {error.code}') from error
    except (urllib.error.URLError, OSError) as error:
        raise ReleaseError(f'GET {url}: {error}') from error


def read_json(url, absent_ok=False):
    data = read_bytes(url, absent_ok)
    if data is None:
        return None
    try:
        value = json.loads(data)
        if not isinstance(value, (dict, list)):
            raise ValueError('expected object or array')
        return value
    except (ValueError, UnicodeError) as error:
        raise ReleaseError(f'GET {url}: invalid JSON: {error}') from error


def api(path, absent_ok=False):
    return read_json('https://api.github.com/' + path, absent_ok)


def pages(path, field):
    result = []
    separator = '&' if '?' in path else '?'
    for page in range(1, 1001):
        items = api(f'{path}{separator}per_page=100&page={page}')[field]
        result.extend(items)
        if len(items) < 100:
            return result
    raise ReleaseError(f'pagination bound exceeded for {path}')


def branch_sha(repository, branch):
    data = api(f'repos/{repository}/git/ref/heads/{urllib.parse.quote(branch, safe="")}', absent_ok=True)
    if data is None:
        raise ReleaseError(f'missing intended branch {branch!r}; no fallback')
    return data['object']['sha']


def pypi_files(project, pep440):
    data = read_json(f'https://pypi.org/pypi/{project}/{pep440}/json', absent_ok=True)
    if data is None:
        return {}
    result = {}
    for item in data['urls']:
        name = item['filename']
        if item['yanked'] or name in result:
            raise ReleaseError(f'recovery-conflict: PyPI item {name} is yanked or duplicated')
        result[name] = item['digests']['sha256']
    return result


def sha256(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def text_sha256(path):
    return hashlib.sha256(Path(path).read_bytes().replace(b'\r\n', b'\n')).hexdigest()


def digests(root, pattern):
    return {path.name: sha256(path) for path in sorted(Path(root).glob(pattern)) if path.is_file()}


def write_json(path, value):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    Path(path).write_text(json.dumps(value, indent=2, sort_keys=True) + '\n', encoding='utf-8')


def extract(archive, target):
    with zipfile.ZipFile(archive) as source:
        seen = set()
        for entry in source.infolist():
            name = PurePosixPath(entry.filename)
            if (name.is_absolute() or '..' in name.parts or ':' in entry.filename
                    or '\\' in entry.filename or entry.filename in seen
                    or stat.S_ISLNK(entry.external_attr >> 16)):
                raise ReleaseError(f'recovery-conflict: unsafe artifact path {entry.filename!r}')
            seen.add(entry.filename)
        source.extractall(target)
