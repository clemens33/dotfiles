#!/bin/sh
# Offline Dock migration contract. No real defaults writes or Dock restarts.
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
from urllib.parse import unquote, urlsplit

script = Path(sys.argv[1])
assert script.is_file(), f'missing Dock migration command: {script}'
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
home = Path.home()
preferences = root / 'settings.plist'
original = plistlib.loads((root / 'original.plist').read_bytes())
with (root / 'events').open('a') as log:
    log.write(json.dumps([command, *args]) + '\n')
if command == 'uname':
    print('Darwin')
elif command == 'defaults' and args[:2] == ['export', 'com.apple.dock']:
    data = preferences.read_bytes()
    if args[2] == '-':
        sys.stdout.buffer.write(data)
    else:
        Path(args[2]).write_bytes(data)
elif command == 'defaults' and args[:4] == ['write', 'com.apple.dock', 'persistent-apps', '-array']:
    backups = [file for file in home.rglob('*.plist') if file.name != 'Info.plist'
               and plistlib.loads(file.read_bytes()) == original]
    assert backups, 'persistent-apps was about to change without an exact exported backup'
    current = plistlib.loads(preferences.read_bytes())
    tiles = []
    for arg in args[4:]:
        try:
            tiles.append(plistlib.loads(arg.encode()))
        except plistlib.InvalidFileException:
            xml = f'<?xml version="1.0"?><plist version="1.0">{arg}</plist>'
            tiles.append(plistlib.loads(xml.encode()))
    assert all(isinstance(tile, dict) for tile in tiles), 'defaults -array arguments must be dictionaries'
    current['persistent-apps'] = tiles
    preferences.write_bytes(plistlib.dumps(current))
elif command == 'killall' and args == ['Dock']:
    assert plistlib.loads(preferences.read_bytes()) != original, 'Dock restarted before migration'
else:
    sys.exit(f'unexpected Dock fixture command: {command} {args}')
'''

AUDIT = r'''
import os
from pathlib import Path
import sys

stubs = Path(os.environ['DOCK_FIXTURE']) / 'bin'

def check(event, arguments):
    if event != 'subprocess.Popen':
        return
    executable = os.fsdecode(arguments[0])
    command = Path(executable).name
    if command not in ('defaults', 'killall', 'uname', 'plutil'):
        raise AssertionError(f'not an offline Dock command: {executable}')
    if command in ('defaults', 'killall') and '/' in executable and Path(executable).parent != stubs:
        raise AssertionError(f'fixture forbids using real {executable}')

sys.addaudithook(check)
'''


def tile(path, identifier, label, guid):
    return {'tile-type': 'file-tile', 'GUID': guid, 'tile-data': {
        'bundle-identifier': identifier, 'file-label': label,
        'file-data': {'_CFURLString': path.as_uri() + '/', '_CFURLStringType': 15},
        'book': b'fixture bookmark', 'file-mod-date': 101,
    }}


def setup(directory):
    home = directory / 'home with a space'
    home.mkdir()
    stubs = directory / 'bin'
    stubs.mkdir()
    for name in ('defaults', 'killall', 'uname'):
        stub = stubs / name
        stub.write_text(f'#!{sys.executable}\n{STUB}')
        stub.chmod(0o700)
    (directory / 'sitecustomize.py').write_text(AUDIT)
    beta = home / 'Applications/Google Chrome Beta.app'
    info = beta / 'Contents/Info.plist'
    info.parent.mkdir(parents=True)
    info.write_bytes(plistlib.dumps({'CFBundleIdentifier': BETA_ID, 'CFBundleExecutable': 'Google Chrome Beta',
                                     'CFBundleDisplayName': 'Google Chrome Beta'}))
    original_tile = tile(home / 'Applications/Chrome Automation.app', LEGACY_ID, 'Chrome Automation', 23)
    stable = tile(Path('/Applications/Google Chrome.app'), 'com.google.Chrome', 'Google Chrome', 22)
    other = tile(Path('/Applications/Another.app'), 'fixture.other', 'Another', 24)
    baseline = {'persistent-apps': [stable, original_tile, other], 'persistent-others': [other],
                'show-process-indicators': True, 'show-recents': False}
    env = dict(os.environ, HOME=str(home), PATH=f"{stubs}{os.pathsep}{os.environ['PATH']}",
               DOCK_FIXTURE=str(directory), PYTHONPATH=str(directory), PYTHONDONTWRITEBYTECODE='1')
    return home, beta, baseline, env


def invoke(directory, env, *args, rc=0):
    events = directory / 'events'
    events.write_text('')
    completed = subprocess.run([sys.executable, str(script), *args], env=env,
                               text=True, capture_output=True, timeout=15)
    assert completed.returncode == rc, (args, completed.returncode, completed.stdout, completed.stderr)
    calls = [json.loads(line) for line in events.read_text().splitlines()]
    return [call for call in calls if call[0] == 'killall' or call[:2] == ['defaults', 'write']]


def seed(directory, state):
    contents = plistlib.dumps(state)
    (directory / 'original.plist').write_bytes(contents)
    preferences = directory / 'settings.plist'
    preferences.write_bytes(contents)
    return preferences


with tempfile.TemporaryDirectory(prefix='watch-dock-fixture-') as tmp:
    directory = Path(tmp)
    home, beta, baseline, env = setup(directory)
    preferences = seed(directory, baseline)
    assert not invoke(directory, env, 'plan'), 'plan changed the Dock'
    assert plistlib.loads(preferences.read_bytes()) == baseline
    assert {file.name for file in home.rglob('*.plist')} == {'Info.plist'}, 'plan wrote a backup'
    calls = invoke(directory, env, 'apply')
    assert len(calls) == 2 and calls[0][:4] == ['defaults', 'write', 'com.apple.dock', 'persistent-apps'], calls
    assert calls[1] == ['killall', 'Dock'], calls
    result = plistlib.loads(preferences.read_bytes())
    new_tiles = result['persistent-apps']
    stable, original_tile, other = baseline['persistent-apps']
    assert len(new_tiles) == 3 and new_tiles[0] == stable and new_tiles[2] == other, new_tiles
    data = new_tiles[1]['tile-data']
    assert data['bundle-identifier'] == BETA_ID, data
    url = urlsplit(data['file-data']['_CFURLString'])
    assert url.scheme == 'file' and Path(unquote(url.path)) == beta, data
    assert {**result, 'persistent-apps': baseline['persistent-apps']} == baseline
    assert not invoke(directory, env, 'apply'), 'second apply wrote preferences or restarted the Dock'
    assert plistlib.loads(preferences.read_bytes()) == result

    beta_elsewhere = tile(beta, BETA_ID, 'Google Chrome Beta', 25)
    for malformed in ([stable, other], [original_tile, original_tile],
                      [beta_elsewhere, stable, original_tile, other]):
        unchanged = {**baseline, 'persistent-apps': malformed}
        seed(directory, unchanged)
        assert not invoke(directory, env, 'apply', rc=1), malformed
        assert plistlib.loads(preferences.read_bytes()) == unchanged

    seed(directory, baseline)
    beta.rename(beta.with_suffix('.not-installed'))
    assert not invoke(directory, env, 'apply', rc=1), 'migrated without an installed Beta'
    assert plistlib.loads(preferences.read_bytes()) == baseline
print('PASS: Dock migration backups, index, identity, isolation, refusals and idempotence')
PY
