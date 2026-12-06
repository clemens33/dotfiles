#!/bin/sh
# Offline contract for the Chrome automation launcher. All Chrome, process,
# and listener operations are fixtures. The launch modes are the test oracle.
set -eu

ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/bin/chrome-automation" "$ROOT/scripts/chrome-automation-app.sh" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import time

LAUNCHER = Path(sys.argv[1]).resolve()
APP_INSTALLER = Path(sys.argv[2]).resolve()
HEADLESS_PID = 410001
INTERACTIVE_PID = 410002
OTHER_PID = 410003
VISIBLE_PID = 410004

STUB = r'''
import json
import os
from pathlib import Path
import sys
import time

name = Path(sys.argv[0]).name
args = sys.argv[1:]
directory = Path(os.environ['FOCUS_FIXTURE'])
state_path = directory / 'state.json'
state = json.loads(state_path.read_text())
with (directory / 'calls.jsonl').open('a') as log:
    log.write(json.dumps([name, *args]) + '\n')

if name == 'uname':
    print(state['platform'])
elif name == 'ps':
    for pid, argv in state['processes'].items():
        print(f'{pid:>7} ' + ' '.join(argv))
    if state.get('release_on_ps'):
        state['processes'].pop(str(state.pop('release_on_ps')))
        state_path.write_text(json.dumps(state))
elif name == 'lsof':
    if not state['listener']:
        sys.exit(1)
    print(state['listener'])
elif name == 'curl':
    if not state['ready']:
        sys.exit(1)
    if args[-1:] == ['http://127.0.0.1:9222/json/list']:
        if args[:3] != ['-q', '--noproxy', '*'] or state.get('page_discovery_fails'):
            sys.exit(1)
        print(json.dumps(state.get('targets', [{'id': 'existing-tab', 'type': 'page'}])))
    elif args[-1:] != ['http://127.0.0.1:9222/json/version']:
        sys.exit(1)
    elif '-o' not in args:
        if args[:3] != ['-q', '--noproxy', '*']:
            sys.exit('fixture curl: discovery must bypass curl configuration and proxies')
        print(json.dumps({'webSocketDebuggerUrl': state.get(
            'websocket_url', 'ws://untrusted.invalid:9999/devtools/browser/fixture-123',
        )}))
elif name == 'open':
    if '--args' not in args or state['processes'].get(str(410002)):
        sys.exit('fixture open: invalid launch or profile still busy')
    chrome_args = args[args.index('--args') + 1:]
    chrome = os.environ['FOCUS_CHROME']
    command = [chrome, *chrome_args]
    if '--headless=new' in chrome_args or '--no-startup-window' in chrome_args:
        pid = 410001 if '--headless=new' in chrome_args else 410004
        state['processes'][str(pid)] = command
        state['listener'] = state.get('listener_after_start', pid)
        state['ready'] = state.get('ready_after_start', True)
    else:
        state['processes']['410002'] = command
        state['release_on_ps'] = 410002
        if state.get('hold_signin'):
            (directory / 'signin-open').touch()
            deadline = time.monotonic() + 10
            while not (directory / 'release-signin').exists():
                if time.monotonic() >= deadline:
                    sys.exit('fixture signin timed out')
                time.sleep(0.01)
    state_path.write_text(json.dumps(state))
elif name == 'codesign':
    if args[0] not in ('--sign', '--verify'):
        sys.exit('unexpected fixture codesign arguments')
elif name == 'plutil':
    import plistlib
    path = Path(args[-1])
    try:
        data = plistlib.loads(path.read_bytes())
        if args[0] == '-extract':
            print(data[args[1]])
        elif args[0] == '-replace':
            data[args[1]] = args[3]
            path.write_bytes(plistlib.dumps(data))
        else:
            sys.exit(2)
    except (OSError, KeyError, ValueError):
        sys.exit(1)
elif name not in ('google-chrome', 'osascript'):
    sys.exit('unexpected fixture command: ' + name)
'''

SITE_FIXTURE = r'''
import base64
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import signal
import socket
import struct
import sys

directory = Path(os.environ['FOCUS_FIXTURE'])

class KernelProcessTable:
    @staticmethod
    def sysctl(selectors, count, buffer, length, new_data, new_length):
        if count != 3 or list(selectors)[:2] != [1, 49]:
            raise AssertionError('launcher queried an unsupported kernel process selector')
        pid = str(selectors[2])
        state = json.loads((directory / 'state.json').read_text())
        argv = state['processes'].get(pid)
        failure = state.get('kernel_errors', {}).get(pid)
        if failure or argv is None:
            ctypes.set_errno(getattr(errno, failure or 'ESRCH'))
            return -1
        executable = state.get('executables', {}).get(pid, argv[0])
        payload = (struct.pack('=i', len(argv)) + os.fsencode(executable) + b'\0\0'
                   + b'\0'.join(os.fsencode(arg) for arg in argv) + b'\0')
        size = ctypes.cast(length, ctypes.POINTER(ctypes.c_size_t))
        if size.contents.value < len(payload):
            ctypes.set_errno(errno.ENOMEM)
            return -1
        ctypes.memmove(buffer, payload, len(payload))
        size.contents.value = len(payload)
        return 0

def load_fake_libc(name, *args, **kwargs):
    if name is not None:
        raise AssertionError(f'launcher attempted to load an unstubbed native library: {name}')
    return KernelProcessTable()

def simulated_kill(pid, signum):
    with (directory / 'calls.jsonl').open('a') as log:
        log.write(json.dumps(['kill', pid, int(signum)]) + '\n')
    if signum != signal.SIGTERM:
        raise AssertionError('launcher requested a signal other than SIGTERM')
    state_path = directory / 'state.json'
    state = json.loads(state_path.read_text())
    if str(pid) not in state['processes']:
        raise ProcessLookupError(pid)
    if not state.get('ignore_term'):
        del state['processes'][str(pid)]
        if state['listener'] == pid:
            state['listener'] = None
            state['ready'] = False
        state_path.write_text(json.dumps(state))

def record(*event):
    with (directory / 'calls.jsonl').open('a') as log:
        log.write(json.dumps(event) + '\n')

def server_frame(payload, opcode=1):
    return bytes([0x80 | opcode, len(payload)]) + payload

class FixtureWebSocket:
    def __init__(self, failure):
        self.failure = failure
        self.pending = b''
        self.upgraded = False

    def settimeout(self, timeout):
        if timeout <= 0:
            raise AssertionError('socket operations must have a positive timeout')

    def sendall(self, data):
        if not self.upgraded:
            headers, tail = bytes(data).split(b'\r\n\r\n', 1)
            line, *fields = headers.decode('ascii').split('\r\n')
            headers = dict((key.lower(), value.strip()) for key, value in
                           (field.split(':', 1) for field in fields))
            if (line != 'GET /devtools/browser/fixture-123 HTTP/1.1' or tail
                    or headers.get('host') != '127.0.0.1:9222'
                    or headers.get('upgrade', '').lower() != 'websocket'
                    or headers.get('connection', '').lower() != 'upgrade'
                    or headers.get('sec-websocket-version') != '13'
                    or 'origin' in headers):
                raise AssertionError(f'wrong WebSocket upgrade request: {line}, {headers}')
            key = headers['sec-websocket-key'].encode('ascii')
            if len(base64.b64decode(key, validate=True)) != 16:
                raise AssertionError('bad WebSocket handshake key')
            guid = b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
            accept = base64.b64encode(hashlib.sha1(key + guid).digest())
            status = b'403 Forbidden' if self.failure == 'http' else b'101 Switching Protocols'
            if self.failure == 'accept':
                accept = base64.b64encode(b'wrong handshake digest')
            self.pending = (b'HTTP/1.1 ' + status + b'\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
                            b'Sec-WebSocket-Accept: ' + accept + b'\r\n\r\n'
                            + server_frame(b'{"method":"Target.targetCreated","params":{}}'))
            self.upgraded = True
            return

        data = bytes(data)
        if data[0] != 0x81 or not data[1] & 0x80:
            raise AssertionError('createTarget must use a masked FIN text frame')
        length = data[1] & 0x7f
        offset = 2
        if length == 126:
            length = int.from_bytes(data[2:4], 'big')
            offset = 4
        mask, payload = data[offset:offset + 4], data[offset + 4:]
        if len(payload) != length:
            raise AssertionError('invalid WebSocket frame length')
        message = json.loads(bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload)))
        record('target', message)
        replies = {
            'error': server_frame(b'{"id":1,"error":{"code":-32000,"message":"fixture error"}}'),
            'missing-target': server_frame(b'{"id":1,"result":{}}'),
            'close': server_frame(b'', opcode=8),
            'eof': b'',
            'deadline': b'',
            'oversize': b'\x81\x7f' + (65537).to_bytes(8, 'big'),
            'garbage': server_frame(b'not JSON'),
        }
        self.pending += replies.get(self.failure, server_frame(b'{"id":1,"result":{"targetId":"fixture-tab"}}'))

    def recv(self, size):
        if not self.pending and self.failure == 'deadline':
            raise socket.timeout('fixture peer stopped responding')
        data, self.pending = self.pending[:size], self.pending[size:]
        return data

    def close(self):
        record('ws-close')

def connect_fixture(address, timeout):
    record('ws-connect', address)
    state = json.loads((directory / 'state.json').read_text())
    if (address != ('127.0.0.1', 9222) or timeout <= 0
            or state['listener'] != 410004 or not state['ready']):
        raise AssertionError('bootstrap must connect to the ready visible instance on loopback')
    return FixtureWebSocket(state.get('websocket_failure'))

def block_external_effects(event, args):
    if event == 'subprocess.Popen':
        executable = Path(os.fsdecode(args[0]))
        allowed = {'uname', 'ps', 'lsof', 'curl', 'open', 'google-chrome'}
        if executable.name not in allowed or str(executable) != executable.name:
            raise AssertionError(f'launcher attempted to skip the fixture: {executable}')
    if event in {'socket.connect', 'socket.getaddrinfo', 'os.kill', 'os.killpg', 'os.system'}:
        raise AssertionError(f'launcher attempted an unstubbed effect: {event}')

os.kill = simulated_kill
ctypes.CDLL = load_fake_libc
socket.create_connection = connect_fixture
sys.addaudithook(block_external_effects)
'''


def check(condition, message):
    if not condition:
        raise AssertionError(message)


class Fixture:
    def __init__(self, base):
        self.directory = base
        self.home = base / 'signed profile home'
        self.home.mkdir()
        self.profile_flag = f'--user-data-dir={self.home / ".chrome-automation"}'
        # The browser the launcher opens: a throwaway bundle named like Chrome Beta's.
        app = base / 'Google Chrome Beta.app'
        self.app = app
        self.chrome = str(app / 'Contents/MacOS/Google Chrome Beta')
        Path(self.chrome).parent.mkdir(parents=True)
        Path(self.chrome).touch()
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
            'CFBundleIdentifier': 'com.google.Chrome.beta', 'CFBundleExecutable': 'Google Chrome Beta',
            'CFBundleIconFile': 'app.icns'}))
        (app / 'Contents/Resources').mkdir()
        (app / 'Contents/Resources/app.icns').write_bytes(b'fixture icon\n')
        self.log = base / 'calls.jsonl'
        self.state_path = base / 'state.json'
        self.dock_log = self.home / '.local/state/chrome-automation/dock.log'
        self.stub_bin = base / 'bin'
        self.stub_bin.mkdir()
        commands = ('uname', 'ps', 'lsof', 'curl', 'open', 'google-chrome', 'codesign', 'osascript', 'plutil')
        for name in commands:
            stub = self.stub_bin / name
            stub.write_text(f'#!{sys.executable}\n' + textwrap.dedent(STUB))
            stub.chmod(stat.S_IRWXU)
        (base / 'sitecustomize.py').write_text(textwrap.dedent(SITE_FIXTURE))
        self.env = os.environ.copy()
        for var in ('AE_SESSION', 'CLAUDECODE', 'CHROME_AUTOMATION_MODE', 'PYTHONSAFEPATH', 'XDG_STATE_HOME'):
            self.env.pop(var, None)
        self.env.update(
            HOME=str(self.home),
            PATH=f'{self.stub_bin}{os.pathsep}{os.environ["PATH"]}',
            PYTHONPATH=str(base),
            PYTHONDONTWRITEBYTECODE='1',
            FOCUS_FIXTURE=str(base),
            FOCUS_CHROME=self.chrome,
            CHROME_AUTOMATION_APP=str(app),
            CHROME_AUTOMATION_TIMEOUT='0.5',
        )

    def command(self, *flags):
        return [self.chrome, *flags]

    @property
    def automation(self):
        return self.command(self.profile_flag, '--headless=new', '--remote-debugging-port=9222')

    @property
    def visible(self):
        return self.command(self.profile_flag, '--no-startup-window', '--remote-debugging-port=9222')

    def reset(self, *, platform='Darwin', processes=None, listener=None, ready=False, **state):
        self.log.write_text('')
        self.state_path.write_text(json.dumps(dict(
            platform=platform, processes=processes or {}, listener=listener, ready=ready, **state,
        )))

    def run(self, *args, exit_code=0, **env):
        return self.run_entrypoint([LAUNCHER, *args], exit_code, env)

    def run_entrypoint(self, command, exit_code, env):
        result = subprocess.run(
            command, env=dict(self.env, **env), text=True, capture_output=True, timeout=15,
        )
        check(result.returncode == exit_code,
              f'{command}: expected exit {exit_code}, got {result.returncode}\n{result.stdout}{result.stderr}')
        return result

    def install_dock(self):
        launcher = self.home / '.local/bin/chrome-automation'
        launcher.parent.mkdir(parents=True)
        launcher.symlink_to(LAUNCHER)
        app = self.home / 'Applications/Chrome Automation.app'
        self.run_entrypoint(['sh', APP_INSTALLER, app], 0, {})
        self.dock = app / 'Contents/MacOS/launcher'

    def run_dock(self, exit_code=0, **env):
        return self.run_entrypoint([self.dock], exit_code, env)

    def events(self, *names):
        return [event for line in self.log.read_text().splitlines()
                if (event := json.loads(line))[0] in names]

    def mutations(self):
        return self.events('open', 'kill', 'google-chrome')


def automation_flags(event, fixture):
    check(event[0] == 'open', f'expected a launch: {event}')
    delimiter = event.index('--args')
    flags = event[delimiter + 1:]
    check(str(fixture.app) in event[1:delimiter], 'launch did not select the Chrome Beta bundle by path')
    options = ''.join(arg.removeprefix('-') for arg in event[1:delimiter] if arg.startswith('-'))
    check('g' in options and 'n' in options, 'launch omitted background or separate-instance open option')
    check('--remote-debugging-port=9222' in flags, 'automation must serve its existing debug port')
    check([arg for arg in flags if arg.startswith('--user-data-dir')] == [fixture.profile_flag],
          'automation must use the existing profile, including spaces in its path')
    return flags


def assert_headless(event, fixture):
    check('--headless=new' in automation_flags(event, fixture), 'automation must start headless by default')


def assert_visible(event, fixture):
    flags = automation_flags(event, fixture)
    check('--no-startup-window' in flags, 'visible mode must wait for a background tab to open the first window')
    check(not any(arg.startswith('--headless') for arg in flags), 'visible mode must allow the owner to see Chrome')
    check('--restore-last-session' not in flags, 'visible mode must avoid requesting any startup windows')
    assert_background_target(fixture)


def assert_background_target(fixture):
    check(fixture.events('ws-connect') == [['ws-connect', ['127.0.0.1', 9222]]],
          'the launcher must bootstrap the visible window once on loopback')
    check(fixture.events('target') == [
        ['target', {'id': 1, 'method': 'Target.createTarget',
                    'params': {'url': 'about:blank', 'background': True}}],
    ], 'visible mode must create exactly one background about:blank target')


def assert_interactive(event, fixture):
    check(event[0] == 'open', f'expected a sign-in launch: {event}')
    delimiter = event.index('--args')
    flags = event[delimiter + 1:]
    check(str(fixture.app) in event[1:delimiter], 'sign-in did not select the Chrome Beta bundle by path')
    check('-W' in event[1:delimiter], 'sign-in must wait for the user to quit Chrome')
    check([arg for arg in flags if arg.startswith('--user-data-dir')] == [fixture.profile_flag],
          'sign-in must use the same profile as seat automation')
    check(not any(arg.startswith(('--headless', '--remote-debugging', '--no-startup-window')) for arg in flags),
          'sign-in must show a window and expose no debug interface')


def test_start(fixture):
    # The signed-in browser starts visible by default; headless is the explicit, rarer choice.
    fixture.reset()
    fixture.run(CHROME_AUTOMATION_MODE='headless')
    (launch,) = fixture.mutations()
    assert_headless(launch, fixture)
    check(fixture.events('lsof') and fixture.events('curl'), 'start reported success without checking readiness')
    fixture.run('start', CHROME_AUTOMATION_MODE='headless')
    check(fixture.mutations() == [launch], 'a second start changed the running browser')
    fixture.run('headless')
    check(fixture.mutations() == [launch], 'explicit headless changed an already ready headless browser')
    check(not fixture.events('ws-connect', 'target'), 'headless and no-op starts must not bootstrap a window')

    fixture.reset(processes={OTHER_PID: fixture.command(fixture.profile_flag)}, listener=OTHER_PID)
    fixture.run('start', exit_code=1)
    check(not fixture.mutations(), 'start acted on a windowed owner session')

    fixture.reset(listener=OTHER_PID, ready=True)
    fixture.run('start', exit_code=1)
    check(not fixture.mutations(), 'start acted while another process owned the debug port')

    for failed_readiness in ({'listener_after_start': OTHER_PID}, {'ready_after_start': False}):
        fixture.reset(**failed_readiness)
        fixture.run('start', exit_code=1, CHROME_AUTOMATION_MODE='headless')
        (launch,) = fixture.events('open')
        assert_headless(launch, fixture)
        check(all(event == ['kill', HEADLESS_PID, signal.SIGTERM] for event in fixture.events('kill')),
              'readiness failure signalled a process the launcher does not own')


def test_visible(fixture):
    fixture.reset()
    fixture.run('visible')
    (launch,) = fixture.mutations()
    assert_visible(launch, fixture)
    check(fixture.events('lsof') and fixture.events('curl'), 'visible start did not check debug port readiness')
    status = fixture.run('status')
    check('visible' in status.stdout.lower() and fixture.mutations() == [launch],
          'status must report visible mode without changing it')
    fixture.run('start', AE_SESSION='agent', CHROME_AUTOMATION_MODE='visible')
    assert_visible(launch, fixture)
    check(fixture.mutations() == [launch], 'ensuring Chrome runs must preserve an active visible session')

    fixture.reset()
    fixture.run('start', CHROME_AUTOMATION_MODE='visible')
    (launch,) = fixture.mutations()
    assert_visible(launch, fixture)

    fixture.reset()
    fixture.run('start', exit_code=1, CHROME_AUTOMATION_MODE='unknown')
    check(not fixture.mutations(), 'an invalid default mode changed Chrome state')

    fixture.reset()
    fixture.run('start', CHROME_AUTOMATION_MODE='')
    (launch,) = fixture.mutations()
    assert_visible(launch, fixture)

    # With nothing set, the default is visible, and an agent may not start it.
    fixture.reset()
    fixture.run('start')
    (launch,) = fixture.mutations()
    assert_visible(launch, fixture)
    fixture.reset()
    fixture.run('start', exit_code=1, AE_SESSION='agent')
    check(not fixture.mutations(), 'an agent started the signed-in visible browser through the default')

    for variable in ('AE_SESSION', 'CLAUDECODE'):
        fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True)
        fixture.run('visible', exit_code=1, **{variable: 'agent'})
        check(not fixture.mutations(), f'{variable} allowed explicit visible to switch Chrome modes')
        fixture.reset()
        fixture.run('start', exit_code=1, CHROME_AUTOMATION_MODE='visible', **{variable: 'agent'})
        check(not fixture.mutations(), f'{variable} allowed visible to launch through the default mode')

    fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True)
    fixture.run('visible')
    term, launch = fixture.mutations()
    check(term == ['kill', HEADLESS_PID, signal.SIGTERM], 'switching to visible must stop the matching headless Chrome')
    assert_visible(launch, fixture)

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True)
    fixture.run('visible')
    term, launch = fixture.mutations()
    check(term == ['kill', VISIBLE_PID, signal.SIGTERM], 'visible refresh must stop the matching visible Chrome')
    assert_visible(launch, fixture)

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True)
    fixture.run(AE_SESSION='agent')
    check(not fixture.mutations(), 'ensuring Chrome runs must preserve an active visible session')
    check(not fixture.events('ws-connect', 'target'), 'a visible no-op must not create another target')
    fixture.run('headless')
    term, launch = fixture.mutations()
    check(term == ['kill', VISIBLE_PID, signal.SIGTERM], 'switching to headless must stop the matching visible Chrome')
    assert_headless(launch, fixture)
    status = fixture.run('status')
    check('headless' in status.stdout.lower() and fixture.mutations() == [term, launch],
          'status must report headless mode without changing it')

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True)
    fixture.run('stop')
    check(fixture.mutations() == [['kill', VISIBLE_PID, signal.SIGTERM]], 'stop must handle confirmed visible Chrome')

    fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True, ignore_term=True)
    fixture.run('visible', exit_code=1)
    check(fixture.mutations() == [['kill', HEADLESS_PID, signal.SIGTERM]],
          'switching modes must wait for the existing Chrome to release the profile')

    old_windowed = fixture.command(fixture.profile_flag, '--remote-debugging-port=9222')
    cases = (
        {'processes': {OTHER_PID: old_windowed}},
        {'processes': {OTHER_PID: [*fixture.visible, '--headless=new']}},
        {'processes': {OTHER_PID: [*old_windowed, '--no-startup-window=false']}},
        {'processes': {OTHER_PID: fixture.visible}, 'executables': {OTHER_PID: '/usr/bin/other'}},
        {'processes': {OTHER_PID: fixture.visible}, 'kernel_errors': {OTHER_PID: 'EPERM'}},
        {'processes': {}},
    )
    for foreign in cases:
        fixture.reset(listener=OTHER_PID, ready=True, **foreign)
        for mode in ('start', 'headless', 'visible'):
            fixture.run(mode, exit_code=1)
            check(not fixture.mutations(), f'{mode} attempted to replace an unconfirmed Chrome or a foreign listener')

def test_visible_bootstrap_failure(fixture):
    failures = (
        ({'websocket_url': 'ws://localhost/devtools/browser/invalid%20id'}, 0, 0),
        ({'websocket_failure': 'http'}, 1, 0),
        ({'websocket_failure': 'accept'}, 1, 0),
        *(({'websocket_failure': failure}, 1, 1)
          for failure in ('error', 'missing-target', 'close', 'eof', 'oversize', 'garbage', 'deadline')),
    )
    for state, connections, requests in failures:
        fixture.reset(**state)
        fixture.run('visible', exit_code=1)
        launch, term = fixture.mutations()
        check(launch[0] == 'open' and term == ['kill', VISIBLE_PID, signal.SIGTERM],
              f'failed bootstrap must stop only the just-launched visible Chrome: {state}')
        check(not json.loads(fixture.state_path.read_text())['processes'],
              f'failed bootstrap left the profile in use: {state}')
        check(len(fixture.events('ws-connect')) == connections and len(fixture.events('target')) == requests,
              f'failed bootstrap continued after a bad reply or retried target creation: {state}')


def test_stop(fixture):
    fixture.reset()
    fixture.run('stop')
    check(not fixture.mutations(), 'stop signalled or launched Chrome with no matching process')

    wrong_profile = fixture.command(fixture.profile_flag + '-backup', '--headless=new', '--remote-debugging-port=9222')
    helper = [*fixture.automation, '--type=renderer']
    fixture.reset(processes={HEADLESS_PID: fixture.automation, INTERACTIVE_PID: helper, OTHER_PID: wrong_profile},
                  listener=HEADLESS_PID, ready=True)
    fixture.run('stop')
    check(fixture.mutations() == [['kill', HEADLESS_PID, signal.SIGTERM]],
          'stop must signal only the matching headless Chrome')

    for mismatch in (
        fixture.command(fixture.profile_flag, '--remote-debugging-port=9222'),
        fixture.command(fixture.profile_flag, '--headless=new', '--remote-debugging-port=9333'),
    ):
        fixture.reset(processes={OTHER_PID: mismatch}, listener=OTHER_PID, ready=True)
        fixture.run('stop', exit_code=1)
        check(not fixture.mutations(), f'stop signalled or launched a mismatched Chrome: {mismatch}')

    fixture.reset(processes={OTHER_PID: ['other-program', *fixture.automation]})
    fixture.run('stop')
    check(not fixture.mutations(), 'stop interpreted another executable as Chrome')

    fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ignore_term=True)
    fixture.run('stop', exit_code=1)
    check(fixture.mutations() == [['kill', HEADLESS_PID, signal.SIGTERM]],
          'stop must report timeout without escalating the signal')

    false_identities = (
        {'executables': {OTHER_PID: '/usr/bin/other'}},
        {'kernel_errors': {OTHER_PID: 'EPERM'}},
        {'kernel_errors': {OTHER_PID: 'ESRCH'}},
    )
    for false_identity in false_identities:
        fixture.reset(processes={OTHER_PID: fixture.automation}, listener=OTHER_PID, **false_identity)
        fixture.run('stop', exit_code=1)
        check(not fixture.mutations(), f'stop signalled Chrome without matching kernel identity: {false_identity}')

    misleading_profile = fixture.command(fixture.profile_flag + ' --backup',
                                         '--headless=new', '--remote-debugging-port=9222')
    fixture.reset(processes={OTHER_PID: misleading_profile}, listener=OTHER_PID)
    fixture.run('stop', exit_code=1)
    check(not fixture.mutations(), 'stop read part of a different profile as a separate argument')


def test_signin(fixture):
    for variable in ('AE_SESSION', 'CLAUDECODE'):
        fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True)
        fixture.run('signin', exit_code=1, **{variable: 'agent'})
        check(not fixture.mutations(), f'{variable} allowed agent sign-in to change Chrome state')

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True)
    fixture.run('signin', exit_code=1, CHROME_AUTOMATION_MODE='unknown')
    check(not fixture.mutations(), 'an invalid default mode allowed sign-in to change Chrome state')

    fixture.reset(processes={INTERACTIVE_PID: fixture.command(fixture.profile_flag)})
    fixture.run('signin', exit_code=1)
    check(not fixture.mutations(), 'sign-in acted on an already interactive owner session')

    fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True, hold_signin=True)
    signing_in = subprocess.Popen([LAUNCHER, 'signin'], env=fixture.env, text=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 8
        while signing_in.poll() is None and not (fixture.directory / 'signin-open').exists():
            check(time.monotonic() < deadline, 'sign-in never opened the interactive fixture')
            time.sleep(0.01)
        check(signing_in.poll() is None, 'sign-in exited before the owner could quit Chrome')
        term, interactive = fixture.mutations()
        check(term == ['kill', HEADLESS_PID, signal.SIGTERM], 'sign-in must stop only the matching headless process')
        assert_interactive(interactive, fixture)
        fixture.run('start', exit_code=1)
        fixture.run('stop', exit_code=1)
        check(fixture.mutations() == [term, interactive], 'another invocation crossed the sign-in handoff')
    finally:
        (fixture.directory / 'release-signin').touch()
        stdout, stderr = signing_in.communicate(timeout=15)
    check(signing_in.returncode == 0, f'sign-in did not resume automation after profile release\n{stdout}{stderr}')
    check(len(fixture.mutations()) == 3, 'sign-in must start precisely one new headless instance')
    assert_headless(fixture.mutations()[-1], fixture)

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True)
    fixture.run('signin')
    term, interactive, resumed = fixture.mutations()
    check(term == ['kill', VISIBLE_PID, signal.SIGTERM], 'sign-in must stop only the matching visible process')
    assert_interactive(interactive, fixture)
    assert_visible(resumed, fixture)


def test_linux_start(fixture):
    fixture.reset(platform='Linux')
    fixture.run('start', CHROME_AUTOMATION_MODE='visible')
    (launch,) = fixture.mutations()
    check(launch[0] == 'google-chrome' and sorted(launch[1:]) == sorted([
        '--remote-debugging-port=9222', fixture.profile_flag,
    ]), 'Linux start must keep the previous Chrome arguments')
    for mode in ('headless', 'visible', 'dock', 'signin', 'stop', 'status'):
        fixture.run(mode, exit_code=1)
    check(fixture.mutations() == [launch], 'a macOS-only mode changed Chrome state on Linux')

def test_dock(fixture):
    fixture.reset()
    fixture.install_dock()
    fixture.run_dock(CHROME_AUTOMATION_MODE='headless')
    launches = fixture.mutations()
    check(len(launches) == 1, f'Dock with no running Chrome must launch visible once: {launches}')
    assert_visible(launches[0], fixture)

    fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True)
    fixture.run_dock()
    term, launch = fixture.mutations()
    check(term == ['kill', HEADLESS_PID, signal.SIGTERM], 'Dock must switch only our headless Chrome')
    assert_visible(launch, fixture)

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True)
    running = fixture.state_path.read_text()
    fixture.run_dock()
    check(not fixture.mutations() and not fixture.events('ws-connect', 'target'),
          'Dock must preserve the running visible instance and its tabs')
    check(fixture.state_path.read_text() == running, 'Dock changed the running visible instance')

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True,
                  targets=[{'id': 'worker', 'type': 'service_worker'}])
    fixture.run_dock()
    check(not fixture.mutations(), 'Dock restarted the empty visible instance')
    assert_background_target(fixture)

    fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, ready=True,
                  targets=[], websocket_failure='error')
    fixture.run_dock(exit_code=1)
    check(not fixture.mutations(), 'a failed Dock bootstrap stopped an existing visible instance')
    assert_background_target(fixture)

    unavailable = (
        {'ready': False},
        {'ready': True, 'page_discovery_fails': True},
        {'ready': True, 'targets': {'type': 'page'}},
    )
    for readiness in unavailable:
        fixture.reset(processes={VISIBLE_PID: fixture.visible}, listener=VISIBLE_PID, **readiness)
        fixture.run_dock(exit_code=1)
        check(not fixture.mutations() and not fixture.events('ws-connect', 'target'),
              'Dock changed a visible instance whose readiness or pages could not be verified')

    for variable in ('AE_SESSION', 'CLAUDECODE'):
        fixture.reset(processes={HEADLESS_PID: fixture.automation}, listener=HEADLESS_PID, ready=True)
        fixture.run_dock(exit_code=1, **{variable: 'agent'})
        check(not fixture.mutations() and not fixture.events('ws-connect', 'target'),
              f'{variable} allowed agent Dock use to change Chrome state')

    old_windowed = fixture.command(fixture.profile_flag, '--remote-debugging-port=9222')
    refusals = (
        ('port', {HEADLESS_PID: fixture.automation}, OTHER_PID),
        ('profile', {OTHER_PID: old_windowed}, None),
    )
    for reason, processes, listener in refusals:
        fixture.reset(processes=processes, listener=listener, ready=True)
        running = fixture.state_path.read_text()
        previous_log = fixture.dock_log.read_text()
        fixture.run_dock(exit_code=1)
        check(not fixture.mutations() and not fixture.events('ws-connect', 'target'),
              f'Dock opened or signalled Chrome despite a foreign {reason} holder')
        check(fixture.state_path.read_text() == running, f'Dock changed state during {reason} refusal')
        log = fixture.dock_log.read_text()
        diagnostic = log[len(previous_log):]
        check(log.startswith(previous_log) and reason in diagnostic.lower() and str(OTHER_PID) in diagnostic,
              f'Dock must append the foreign {reason} refusal and its owner PID to dock.log')
        notices = fixture.events('osascript')
        check(len(notices) == 1, 'Dock must tell the owner about the refusal')
        script = ' '.join(notices[0][1:-1]).lower()
        check('display notification' in script and not any(
            word in script for word in ('display alert', 'display dialog', 'activate')
        ), 'Dock refusal must use a non-modal notification')
        check(reason in notices[0][-1].lower() and str(OTHER_PID) in notices[0][-1],
              'Dock notification must show which resource and PID caused refusal')


check(LAUNCHER.is_file() and os.access(LAUNCHER, os.X_OK), f'missing executable launcher: {LAUNCHER}')
with tempfile.TemporaryDirectory(prefix='test-chrome-automation-') as scratch:
    fixture = Fixture(Path(scratch))
    test_dock(fixture)
    test_visible(fixture)
    test_visible_bootstrap_failure(fixture)
    test_start(fixture)
    test_stop(fixture)
    test_signin(fixture)
    test_linux_start(fixture)
print('PASS: Chrome automation modes, ownership, graceful stop, sign-in handoff, and Dock behaviour')
PY
