#!/bin/sh
# Offline contract for the Chrome automation launcher. All Chrome, process,
# and listener operations are fixtures. The launch modes are the test oracle.
set -eu

ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/bin/chrome-automation" <<'PY'
import json
import os
from pathlib import Path
import signal
import stat
import subprocess
import sys
import tempfile
import textwrap
import time

LAUNCHER = Path(sys.argv[1])
CHROME = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
HEADLESS_PID = 410001
INTERACTIVE_PID = 410002
OTHER_PID = 410003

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
    if args[-1:] != ['http://127.0.0.1:9222/json/version'] or not state['ready']:
        sys.exit(1)
elif name == 'open':
    if '--args' not in args or state['processes'].get(str(410002)):
        sys.exit('fixture open: invalid launch or profile still busy')
    chrome_args = args[args.index('--args') + 1:]
    chrome = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
    command = [chrome, *chrome_args]
    if '--headless=new' in chrome_args:
        state['processes']['410001'] = command
        state['listener'] = state.get('listener_after_start', 410001)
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
elif name != 'google-chrome':
    sys.exit('unexpected fixture command: ' + name)
'''

SITE_FIXTURE = r'''
import ctypes
import errno
import json
import os
from pathlib import Path
import signal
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
        self.log = base / 'calls.jsonl'
        self.state_path = base / 'state.json'
        self.stub_bin = base / 'bin'
        self.stub_bin.mkdir()
        commands = ('uname', 'ps', 'lsof', 'curl', 'open', 'google-chrome')
        for name in commands:
            stub = self.stub_bin / name
            stub.write_text(f'#!{sys.executable}\n' + textwrap.dedent(STUB))
            stub.chmod(stat.S_IRWXU)
        (base / 'sitecustomize.py').write_text(textwrap.dedent(SITE_FIXTURE))
        self.env = os.environ.copy()
        for var in ('AE_SESSION', 'CLAUDECODE', 'PYTHONSAFEPATH', 'XDG_STATE_HOME'):
            self.env.pop(var, None)
        self.env.update(
            HOME=str(self.home),
            PATH=f'{self.stub_bin}{os.pathsep}{os.environ["PATH"]}',
            PYTHONPATH=str(base),
            PYTHONDONTWRITEBYTECODE='1',
            FOCUS_FIXTURE=str(base),
            CHROME_AUTOMATION_TIMEOUT='0.5',
        )

    def command(self, *flags):
        return [CHROME, *flags]

    @property
    def automation(self):
        return self.command(self.profile_flag, '--headless=new', '--remote-debugging-port=9222')

    def reset(self, *, platform='Darwin', processes=None, listener=None, ready=False, **state):
        self.log.write_text('')
        self.state_path.write_text(json.dumps(dict(
            platform=platform, processes=processes or {}, listener=listener, ready=ready, **state,
        )))

    def run(self, *args, exit_code=0, **env):
        result = subprocess.run(
            [LAUNCHER, *args], env=dict(self.env, **env), text=True, capture_output=True, timeout=15,
        )
        check(result.returncode == exit_code,
              f'{args}: expected exit {exit_code}, got {result.returncode}\n{result.stdout}{result.stderr}')
        return result

    def events(self, *names):
        return [event for line in self.log.read_text().splitlines()
                if (event := json.loads(line))[0] in names]

    def mutations(self):
        return self.events('open', 'kill', 'google-chrome')


def assert_headless(event, fixture):
    check(event[0] == 'open', f'expected a launch: {event}')
    delimiter = event.index('--args')
    flags = event[delimiter + 1:]
    check('Google Chrome' in event[1:delimiter], 'launch did not select signed Google Chrome')
    options = ''.join(arg.removeprefix('-') for arg in event[1:delimiter] if arg.startswith('-'))
    check('g' in options and 'n' in options, 'launch omitted background or separate-instance open option')
    check('--headless=new' in flags, 'automation must start headless')
    check('--remote-debugging-port=9222' in flags, 'automation must serve its existing debug port')
    check([arg for arg in flags if arg.startswith('--user-data-dir')] == [fixture.profile_flag],
          'automation must use the existing profile, including spaces in its path')


def assert_interactive(event, fixture):
    check(event[0] == 'open', f'expected a sign-in launch: {event}')
    delimiter = event.index('--args')
    flags = event[delimiter + 1:]
    check('Google Chrome' in event[1:delimiter], 'sign-in did not select signed Google Chrome')
    check('-W' in event[1:delimiter], 'sign-in must wait for the user to quit Chrome')
    check([arg for arg in flags if arg.startswith('--user-data-dir')] == [fixture.profile_flag],
          'sign-in must use the same profile as seat automation')
    check(not any(arg.startswith(('--headless', '--remote-debugging', '--no-startup-window')) for arg in flags),
          'sign-in must show a window and expose no debug interface')


def test_start(fixture):
    fixture.reset()
    fixture.run()
    (launch,) = fixture.mutations()
    assert_headless(launch, fixture)
    check(fixture.events('lsof') and fixture.events('curl'), 'start reported success without checking readiness')
    fixture.run('start')
    check(fixture.mutations() == [launch], 'a second start changed the running browser')

    fixture.reset(processes={OTHER_PID: fixture.command(fixture.profile_flag)}, listener=OTHER_PID)
    fixture.run('start', exit_code=1)
    check(not fixture.mutations(), 'start acted on a windowed owner session')

    fixture.reset(listener=OTHER_PID, ready=True)
    fixture.run('start', exit_code=1)
    check(not fixture.mutations(), 'start acted while another process owned the debug port')

    for failed_readiness in ({'listener_after_start': OTHER_PID}, {'ready_after_start': False}):
        fixture.reset(**failed_readiness)
        fixture.run('start', exit_code=1)
        (launch,) = fixture.events('open')
        assert_headless(launch, fixture)
        check(all(event == ['kill', HEADLESS_PID, signal.SIGTERM] for event in fixture.events('kill')),
              'readiness failure signalled a process the launcher does not own')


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


def test_linux_start(fixture):
    fixture.reset(platform='Linux')
    fixture.run('start')
    (launch,) = fixture.mutations()
    check(launch[0] == 'google-chrome' and sorted(launch[1:]) == sorted([
        '--remote-debugging-port=9222', fixture.profile_flag,
    ]), 'Linux start must keep the previous Chrome arguments')
    for mode in ('signin', 'stop', 'status'):
        fixture.run(mode, exit_code=1)
    check(fixture.mutations() == [launch], 'a macOS-only mode changed Chrome state on Linux')


check(LAUNCHER.is_file() and os.access(LAUNCHER, os.X_OK), f'missing executable launcher: {LAUNCHER}')
with tempfile.TemporaryDirectory(prefix='test-chrome-automation-') as scratch:
    fixture = Fixture(Path(scratch))
    test_start(fixture)
    test_stop(fixture)
    test_signin(fixture)
    test_linux_start(fixture)
print('PASS: Chrome automation launch, ownership, graceful stop, and sign-in handoff')
PY
