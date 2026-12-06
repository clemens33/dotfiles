#!/bin/sh
# Edge cases of scripts/chrome-automation-watch.sh (the opt-in keep-alive LaunchAgent), offline:
# launchctl is a fixture, HOME is a throwaway directory.
#
# Requirement: a named Chrome Beta app (CHROME_AUTOMATION_APP) travels into the agent, so the Dock
# script and the agent pick the same app; enabling again with an identical configuration reloads
# nothing; a failed re-enable puts the previous plist back and loads it again, never leaving a
# working agent unloaded.
set -eu
ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/scripts/chrome-automation-watch.sh" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

script = Path(sys.argv[1])
label = 'at.clemens.chrome-automation-watch'

LAUNCHCTL = r'''
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
root = Path(os.environ['WATCH_AGENT_FIXTURE'])
with (root / 'calls').open('a') as log:
    log.write(json.dumps(args) + '\n')
loaded = root / 'loaded'
if args[0] == 'bootstrap':
    fail = root / 'fail-next-bootstrap'
    if fail.exists():
        fail.unlink()
        sys.exit(5)
    loaded.touch()
elif args[0] == 'bootout':
    if not loaded.exists():
        sys.exit(1)
    loaded.unlink()
elif args[0] == 'print':
    sys.exit(0 if loaded.exists() else 1)
else:
    sys.exit(f'unexpected launchctl command: {args}')
'''


def check(condition, message):
    if not condition:
        raise AssertionError(message)


with tempfile.TemporaryDirectory(prefix='watch-agent-edges-') as tmp:
    directory = Path(tmp)
    home = directory / 'home'
    launcher = home / '.local/bin/chrome-automation'
    launcher.parent.mkdir(parents=True)
    launcher.write_text('#!/bin/sh\nexit 0\n')
    launcher.chmod(0o700)
    stubs = directory / 'bin'
    stubs.mkdir()
    (stubs / 'launchctl').write_text(f'#!{sys.executable}\n{LAUNCHCTL}')
    (stubs / 'launchctl').chmod(0o700)
    (stubs / 'uname').write_text('#!/bin/sh\nprintf "Darwin\\n"\n')
    (stubs / 'uname').chmod(0o700)
    (stubs / 'plutil').write_text('#!/bin/sh\nexit 0\n')
    (stubs / 'plutil').chmod(0o700)
    installed = home / 'Library/LaunchAgents' / f'{label}.plist'
    env = dict(os.environ, HOME=str(home), PATH=f"{stubs}{os.pathsep}{os.environ['PATH']}",
               WATCH_AGENT_FIXTURE=str(directory))
    env.pop('CHROME_AUTOMATION_APP', None)

    def enable(rc=0, **extra):
        (directory / 'calls').write_text('')
        done = subprocess.run(['sh', str(script), 'enable'], env=dict(env, **extra), text=True,
                              capture_output=True, timeout=15)
        check(done.returncode == rc, f'enable: exit {done.returncode}, expected {rc}\n{done.stdout}{done.stderr}')
        return done, [json.loads(line)[0] for line in (directory / 'calls').read_text().splitlines()]

    enable()
    check('CHROME_AUTOMATION_APP' not in plistlib.loads(installed.read_bytes())['EnvironmentVariables'],
          'an unnamed app must not be written into the agent')

    # Identical configuration while loaded: nothing is unloaded or loaded again.
    done, calls = enable()
    check('bootout' not in calls and 'bootstrap' not in calls, f'an identical enable reloaded: {calls}')
    check('Already enabled' in done.stdout, done.stdout)

    # A named app travels into the agent; this is a change, so the agent reloads once.
    app = '/Users/someone/Applications/Google Chrome Beta.app'
    done, calls = enable(CHROME_AUTOMATION_APP=app)
    check(plistlib.loads(installed.read_bytes())['EnvironmentVariables']['CHROME_AUTOMATION_APP'] == app,
          'the named Chrome app did not reach the agent')
    check(calls.count('bootstrap') == 1 and calls.count('bootout') == 1, calls)
    working = installed.read_bytes()

    # A failed re-enable: the previous plist is back and loaded again.
    (directory / 'fail-next-bootstrap').touch()
    done, calls = enable(rc=1, CHROME_AUTOMATION_APP=app + '.other')
    check(installed.read_bytes() == working, 'the previous plist was not put back')
    check((directory / 'loaded').exists(), 'a working agent was left unloaded by a failed re-enable')
    check(calls.count('bootstrap') == 2, f'the previous agent was not loaded again: {calls}')
    check(not [f for f in installed.parent.iterdir() if f.name != installed.name], 'temporary files were left behind')

    # A failed first enable leaves no plist and nothing loaded.
    installed.unlink()
    (directory / 'loaded').unlink()
    (directory / 'fail-next-bootstrap').touch()
    enable(rc=1)
    check(not installed.exists() and not (directory / 'loaded').exists(), 'a failed first enable left state behind')
print('PASS: watch agent edges: app selection, identical re-enable, failed re-enable')
PY
