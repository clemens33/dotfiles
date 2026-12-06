#!/bin/sh
# Rollback contract of scripts/chrome-automation-dock.py, offline: `defaults` and `killall`
# are stubs over a fixture Dock plist, nothing on the host changes.
#
# Requirement: `restore` puts the launcher tile back in place of the Beta tile from a named or the
# newest backup, keeps every Dock change made after that backup, restarts the Dock once and names
# the backup it used; it refuses when the place or the tile is unclear. A failed `defaults write`
# or `killall Dock` during `apply` ends with the backup path and the exact restore command.
set -eu
ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/scripts/chrome-automation-dock.py" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

script = Path(sys.argv[1])
LEGACY_ID = 'at.clemens.chrome-automation'
BETA_ID = 'com.google.Chrome.beta'

STUB = r'''
import json
import os
from pathlib import Path
import plistlib
import sys

command = Path(sys.argv[0]).name
args = sys.argv[1:]
root = Path(os.environ['DOCK_FIXTURE'])
preferences = root / 'settings.plist'
with (root / 'events').open('a') as log:
    log.write(json.dumps([command, *args[:4]]) + '\n')
fail = os.environ.get('DOCK_FAIL', '')
if command == 'uname':
    print('Darwin')
elif command == 'defaults' and args[:2] == ['export', 'com.apple.dock']:
    data = preferences.read_bytes()
    if args[2] == '-':
        sys.stdout.buffer.write(data)
    else:
        Path(args[2]).write_bytes(data)
elif command == 'defaults' and args[:4] == ['write', 'com.apple.dock', 'persistent-apps', '-array']:
    if fail == 'write':
        sys.exit('fixture: write failed')
    current = plistlib.loads(preferences.read_bytes())
    tiles = []
    for arg in args[4:]:
        xml = f'<?xml version="1.0"?><plist version="1.0">{arg}</plist>'
        tiles.append(plistlib.loads(xml.encode()))
    current['persistent-apps'] = tiles
    preferences.write_bytes(plistlib.dumps(current))
elif command == 'killall' and args == ['Dock']:
    if fail == 'killall':
        sys.exit('fixture: killall failed')
    if fail == 'revert':
        # The Dock wrote its own in-memory tiles back when it stopped.
        preferences.write_bytes((root / 'revert.plist').read_bytes())
else:
    sys.exit(f'unexpected Dock fixture command: {command} {args}')
'''


def tile(path, identifier, label, guid):
    return {'tile-type': 'file-tile', 'GUID': guid, 'tile-data': {
        'bundle-identifier': identifier, 'file-label': label,
        'file-data': {'_CFURLString': path.as_uri() + '/', '_CFURLStringType': 15},
        'book': b'fixture bookmark', 'file-mod-date': 101,
    }}


def check(condition, message):
    if not condition:
        raise AssertionError(message)


with tempfile.TemporaryDirectory(prefix='dock-restore-fixture-') as tmp:
    directory = Path(tmp)
    home = directory / 'home with a space'
    home.mkdir()
    stubs = directory / 'bin'
    stubs.mkdir()
    for name in ('defaults', 'killall', 'uname'):
        (stubs / name).write_text(f'#!{sys.executable}\n{STUB}')
        (stubs / name).chmod(0o700)
    beta = home / 'Applications/Google Chrome Beta.app'
    (beta / 'Contents').mkdir(parents=True)
    (beta / 'Contents/Info.plist').write_bytes(plistlib.dumps(
        {'CFBundleIdentifier': BETA_ID, 'CFBundleExecutable': 'Google Chrome Beta'}))
    legacy = tile(home / 'Applications/Chrome Automation.app', LEGACY_ID, 'Chrome Automation', 23)
    stable = tile(Path('/Applications/Google Chrome.app'), 'com.google.Chrome', 'Google Chrome', 22)
    other = tile(Path('/Applications/Another.app'), 'fixture.other', 'Another', 24)
    late = tile(Path('/Applications/Late.app'), 'fixture.late', 'Added after the backup', 26)
    baseline = {'persistent-apps': [stable, legacy, other], 'persistent-others': [other], 'show-recents': False}
    preferences = directory / 'settings.plist'
    env = dict(os.environ, HOME=str(home), PATH=f"{stubs}{os.pathsep}{os.environ['PATH']}",
               DOCK_FIXTURE=str(directory), PYTHONDONTWRITEBYTECODE='1')
    env.pop('CHROME_AUTOMATION_APP', None)
    env.pop('DOCK_FAIL', None)

    def invoke(*args, rc=0, **extra):
        (directory / 'events').write_text('')
        done = subprocess.run([sys.executable, str(script), *args], env=dict(env, **extra),
                              text=True, capture_output=True, timeout=15)
        check(done.returncode == rc, f'{args}: exit {done.returncode}, expected {rc}\n{done.stdout}{done.stderr}')
        events = [json.loads(line) for line in (directory / 'events').read_text().splitlines()]
        return done, [event for event in events if event[0] == 'killall' or event[:2] == ['defaults', 'write']]

    def settings():
        return plistlib.loads(preferences.read_bytes())

    def backups():
        return sorted((home / '.local/state/chrome-automation').glob('dock-backup-*.plist'))

    preferences.write_bytes(plistlib.dumps(baseline))
    done, calls = invoke('apply')
    (first,) = backups()
    check(str(first) in done.stdout and str(first) in done.stdout.split('To go back:')[1],
          f'apply must name the backup and the exact restore command: {done.stdout}')
    check(settings()['persistent-apps'][1]['tile-data']['bundle-identifier'] == BETA_ID, 'apply did not migrate')

    # A change made after the backup must survive the restore.
    after = settings()
    after['persistent-apps'].append(late)
    preferences.write_bytes(plistlib.dumps(after))
    done, calls = invoke('restore', str(first))
    check([call[:2] for call in calls] == [['defaults', 'write'], ['killall', 'Dock']], calls)
    check(str(first) in done.stdout, f'restore must name the backup it used: {done.stdout}')
    restored = settings()['persistent-apps']
    check(restored == [stable, legacy, other, late], f'restore changed more than the one tile: {restored}')
    check(len(backups()) == 2, 'restore must keep a backup of the settings it replaced')

    # Without an argument the newest backup is used; a second restore has nothing to swap.
    invoke('restore', rc=1)
    check(settings()['persistent-apps'] == restored, 'a refused restore changed the Dock')

    # Refusals: no Beta tile, two Beta tiles; both leave the Dock as it is.
    for tiles in ([stable, other], [tile(beta, BETA_ID, 'Beta', 31), stable, tile(beta, BETA_ID, 'Beta', 32)]):
        preferences.write_bytes(plistlib.dumps({**baseline, 'persistent-apps': tiles}))
        done, calls = invoke('restore', str(first), rc=1)
        check(not calls, f'a refused restore wrote or restarted: {calls}')
    check(invoke('restore', str(directory / 'missing.plist'), rc=1)[1] == [], 'missing backup')

    # Failure during apply: the message carries the backup and the exact way back.
    for failure, hint in (('write', 'to go back:'), ('killall', 'killall Dock')):
        preferences.write_bytes(plistlib.dumps(baseline))
        before = len(backups())
        done, calls = invoke('apply', rc=1, DOCK_FAIL=failure)
        check(hint in done.stderr and 'restore' in done.stderr and str(backups()[-1]) in done.stderr,
              f'{failure}: {done.stderr}')
        check(len(backups()) == before + 1, f'{failure}: the backup was not made first')

    # A failed restore must not advertise a restore from its own safety backup (that backup holds
    # the Beta tile, so the command would refuse): going back from a restore is `apply`.
    preferences.write_bytes(plistlib.dumps(baseline))
    invoke('apply')
    before = len(backups())
    done, calls = invoke('restore', str(first), rc=1, DOCK_FAIL='write')
    check(str(backups()[-1]) in done.stderr and ' apply' in done.stderr and 'restore' not in done.stderr.split('to go back:')[1],
          f'a failed restore must name its safety backup and `apply`: {done.stderr}')
    check(len(backups()) == before + 1, 'the safety backup was not made before the write')

    # The Dock overwriting the written tiles when it restarts is caught, with the way back.
    preferences.write_bytes(plistlib.dumps(baseline))
    (directory / 'revert.plist').write_bytes(plistlib.dumps(baseline))
    done, calls = invoke('apply', rc=1, DOCK_FAIL='revert')
    check('after the Dock restart' in done.stderr and 'to go back:' in done.stderr, done.stderr)

    # A tile with the right path and another bundle id is not "already migrated".
    wrong = tile(beta, 'com.example.not-beta', 'Google Chrome Beta', 41)
    preferences.write_bytes(plistlib.dumps({**baseline, 'persistent-apps': [stable, wrong, other]}))
    done, calls = invoke('apply', rc=1)
    check(not calls and 'Already up to date' not in done.stdout, f'a mismatched tile passed as migrated: {done.stdout}')

    # The named Beta app must be Chrome Beta itself.
    (beta / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.google.Chrome'}))
    preferences.write_bytes(plistlib.dumps(baseline))
    check(not invoke('apply', rc=1)[1], 'applied with an app that is not Chrome Beta')
print('PASS: Dock restore keeps later changes, names its backup and refuses unclear states')
PY
