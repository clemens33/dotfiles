#!/bin/sh
# Offline acceptance of the opt-in Dock-click LaunchAgent. launchctl is a fixture.
set -eu
ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/scripts/chrome-automation-dockclick.sh" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

script = Path(sys.argv[1])
assert script.is_file(), f'missing Dock-click agent command: {script}'
label = 'at.clemens.chrome-automation-dockclick'

LAUNCHCTL = r'''
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
root = Path(os.environ['DOCKCLICK_AGENT_FIXTURE'])
with (root / 'calls').open('a') as log:
    log.write(json.dumps(args) + '\n')
loaded = root / 'loaded'
if args[0] == 'bootstrap':
    assert Path(args[2]).is_file(), 'bootstrap was called before installing the plist'
    loaded.touch()
elif args[0] == 'bootout':
    if not loaded.exists():
        sys.exit(1)
    loaded.unlink()
elif args[0] == 'print':
    if not loaded.exists():
        sys.exit(1)
    print('state = running')
elif args[0] not in ('enable', 'disable'):
    sys.exit(f'unexpected launchctl command: {args}')
'''


def executable(file, contents):
    file.write_text(contents)
    file.chmod(0o700)


def run(env, directory, action, *, success=True):
    calls = directory / 'calls'
    calls.write_text('')
    completed = subprocess.run(['sh', str(script), action], env=env,
                               text=True, capture_output=True, timeout=15)
    if success is not None:
        assert (completed.returncode == 0) == success, (action, completed.returncode, completed.stdout, completed.stderr)
    return [json.loads(line) for line in calls.read_text().splitlines()]


with tempfile.TemporaryDirectory(prefix='dockclick-launchagent-') as tmp:
    directory = Path(tmp)
    home = directory / 'home with a space'
    launcher = home / '.local/bin/chrome-automation'
    launcher.parent.mkdir(parents=True)
    installed = home / 'Library/LaunchAgents' / f'{label}.plist'
    stubs = directory / 'bin'
    stubs.mkdir()
    executable(stubs / 'launchctl', f'#!{sys.executable}\n{LAUNCHCTL}')
    executable(stubs / 'uname', '#!/bin/sh\nprintf "Darwin\\n"\n')
    executable(stubs / 'plutil', '#!/bin/sh\nexit 0\n')
    env = dict(os.environ, HOME=str(home), PATH=f"{stubs}{os.pathsep}{os.environ['PATH']}",
               DOCKCLICK_AGENT_FIXTURE=str(directory), AE_SESSION='', CLAUDECODE='')
    domain = f'gui/{os.getuid()}'
    target = f'{domain}/{label}'

    calls = run(env, directory, 'enable', success=False)
    assert not installed.exists() and not (directory / 'loaded').exists(), 'enabled with no launcher'
    assert not any(call[0] in ('bootstrap', 'bootout', 'enable', 'disable') for call in calls), calls
    executable(launcher, '#!/bin/sh\nexit 0\n')

    calls = run(env, directory, 'enable')
    assert [call for call in calls if call[0] == 'bootstrap'] == [['bootstrap', domain, str(installed)]], calls
    config = plistlib.loads(installed.read_bytes())
    assert config['Label'] == label
    assert config['RunAtLoad'] is True and config['KeepAlive'] is True
    assert config['LimitLoadToSessionType'] in ('Aqua', ['Aqua'])
    assert config['ProgramArguments'] == [str(launcher), 'dockclick'], config
    assert config['StandardOutPath'] == str(home / '.local/state/chrome-automation/dockclick.log'), config
    assert config['ProcessType'] == 'Background', config
    current = installed.read_bytes()

    calls = run(env, directory, 'enable')
    assert not any(call[0] in ('bootstrap', 'bootout') for call in calls), f'an unchanged enable reloaded: {calls}'

    calls = run(env, directory, 'status')
    assert calls == [['print', target]], calls
    assert installed.read_bytes() == current and (directory / 'loaded').exists()

    calls = run(env, directory, 'disable')
    assert [call for call in calls if call[0] == 'bootout'] in (
        [['bootout', target]], [['bootout', domain, str(installed)]],
    ), calls
    assert not (directory / 'loaded').exists(), 'the Dock-click agent stayed loaded'
    assert not installed.exists(), 'disabled Dock-click agent would reload at the next login'
    calls = run(env, directory, 'status', success=None)
    assert calls == [['print', target]], calls
print('PASS: Dock-click LaunchAgent opt-in, valid Aqua invocation, status and disable')
PY
