import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent / 'release'))
from release import ReleaseError, version


def main(pre_move_only=False):
    event_name = os.environ['GITHUB_EVENT_NAME']
    if event_name not in {'workflow_dispatch', 'repository_dispatch'}:
        raise ReleaseError(f'unsupported release event {event_name!r}')
    event = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_text())
    payload = event.get('inputs' if event_name == 'workflow_dispatch' else 'client_payload') or {}
    plan = version(payload.get('version'))
    if plan['major'] != 2:
        raise ReleaseError(f"{plan['tag']}: the 3.x release requires the #937 branch move")
    if not pre_move_only:
        repository = os.environ['GITHUB_REPOSITORY']
        try:
            result = subprocess.run(['gh', 'api', f'repos/{repository}'],
                                    check=True, capture_output=True, text=True)
            default = json.loads(result.stdout).get('default_branch')
        except (subprocess.CalledProcessError, OSError, ValueError, AttributeError) as error:
            raise ReleaseError(f'{repository}: cannot read current default branch: {error}') from error
        if not isinstance(default, str) or not default:
            raise ReleaseError(f'{repository}: invalid default branch {default!r}')
        expected = f'{repository}/.github/workflows/release.yml@refs/heads/{default}'
        actual = os.environ.get('GITHUB_WORKFLOW_REF', '')
        if actual != expected:
            raise ReleaseError(f'production requires default workflow {expected!r}; got {actual!r}. '
                               f'Retry release.yml from the default branch {default!r}')
    with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
        output.write(f"tag={plan['tag']}\nsemver={plan['semver']}\n")


if __name__ == '__main__':
    try:
        main(pre_move_only=sys.argv[1:] == ['--pre-move-only'])
    except (ReleaseError, OSError, ValueError, KeyError) as error:
        sys.exit(str(error))
