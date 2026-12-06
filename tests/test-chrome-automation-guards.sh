#!/bin/sh
# Fail-closed guards of bin/chrome-automation, offline: every external command is
# a stub, os.kill is only recorded and the kernel's process record is faked at
# ctypes.CDLL(None), so no process is signalled or launched.
#
# Requirement: only a process that is unambiguously our headless Chrome may be
# signalled, its whole kernel record is checked again right before the signal,
# another holder of the profile is never started over, a failed launch rolls back
# only a process that carries this launch's marker, and a nonsense timeout is refused
# before anything changes. ps joins arguments with spaces, so the kernel's record
# (executable, and arguments with their real boundaries) must agree, and a record
# that cannot be read makes nothing ours. ps and the kernel must name the same
# mode, a bare start never switches a running instance, and nothing is stopped or
# opened while a foreign process owns the port. A visible launch that fails or is
# interrupted stops the instance it launched and no other. The first-window
# client stays within its deadline and accepts only a well-formed answer. On
# macOS some cases also read the real kernel record of harmless children.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
python3 - "$ROOT/bin/chrome-automation" <<'PY'
import base64
import hashlib
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import socket
import subprocess
import sys
import tempfile
import time

LAUNCHER = sys.argv[1]
CHROME = None  # the executable of the throwaway Chrome Beta bundle, set once the scratch directory exists
# Above the largest possible PID, so not even a failed kill recorder could hit a process.
PID = 4200001

STUB = f'''#!{sys.executable}
import json, os, sys
from pathlib import Path
name = Path(sys.argv[0]).name
base = Path(os.environ['GUARD_FIXTURE'])
with (base / 'calls').open('a') as log:
    log.write(json.dumps([name, *sys.argv[1:]]) + '\\n')
if name == 'uname':
    print('Darwin')
elif name == 'ps':
    queue = json.loads((base / 'queue').read_text())
    if queue:  # the kernel table as of this listing
        (base / 'kernel').write_text(json.dumps(queue.pop(0)))
        (base / 'queue').write_text(json.dumps(queue))
    answers = json.loads((base / 'ps').read_text())
    # One answer per call; the last one repeats.
    print(answers.pop(0) if len(answers) > 1 else answers[0])
    (base / 'ps').write_text(json.dumps(answers))
elif name == 'lsof':
    owner = (base / 'lsof').read_text()
    if not owner:
        sys.exit(1)
    print(owner)
elif name == 'curl':
    if not (base / 'curl').read_text():
        sys.exit(1)
    if sys.argv[-1].endswith('/json/list'):
        print((base / 'targets').read_text())
    elif '-o' not in sys.argv:
        print(json.dumps({{'webSocketDebuggerUrl': 'ws://127.0.0.1:9222/devtools/browser/x'}}))
elif name == 'open':
    # What the machine looks like once the launch happened; {{marker}} is this launch's own switch.
    marker = next((a for a in sys.argv[1:] if a.startswith('--chrome-automation-launch=')), '--no-marker')
    after = json.loads((base / 'after').read_text().replace('{{marker}}', marker))
    for key, value in after.items():
        (base / key).write_text(value if isinstance(value, str) else json.dumps(value))
    if os.environ.get('GUARD_INTERRUPT_OPEN'):
        # Ctrl-C while `open` still runs: the launcher (our parent) gets SIGINT.
        import subprocess, time
        subprocess.run(['/bin/kill', '-INT', str(os.getppid())])
        time.sleep(5)
    if os.environ.get('GUARD_OPEN_FAILS'):
        sys.exit(1)
'''

SITE = r'''
import ctypes, json, os, signal, socket, sys
from pathlib import Path

base = Path(os.environ['GUARD_FIXTURE'])


real_kill = os.kill


def record(pid, signum):
    if signum == signal.SIGKILL:  # subprocess.run ending its own child; the launcher never sends it
        return real_kill(pid, signum)
    with (base / 'calls').open('a') as log:
        log.write(json.dumps(['kill', pid]) + '\n')
    if os.environ.get('GUARD_KILL_EXITS'):
        (base / 'ps').write_text(json.dumps(['']))


def bootstrap_fails(address, timeout):
    """Reaching for the new instance's WebSocket: it was replaced, or the owner pressed Ctrl-C."""
    with (base / 'calls').open('a') as log:
        log.write(json.dumps(['connect']) + '\n')
    if os.environ['GUARD_SOCKET'] == 'interrupt':
        raise KeyboardInterrupt
    replacement = json.loads((base / 'replacement').read_text())
    (base / 'ps').write_text(json.dumps([replacement['ps']]))
    (base / 'lsof').write_text(replacement['lsof'])
    raise ConnectionRefusedError('replaced')


if os.environ.get('GUARD_SOCKET'):
    socket.create_connection = bootstrap_fails
os.kill = record
real_cdll = ctypes.CDLL


class Libc:
    """KERN_PROCARGS2 for the PIDs in the fixture; any other PID asks the real kernel on macOS."""

    def __init__(self, *args, **kwargs):
        self.real = real_cdll(*args, **kwargs)

    def sysctl(self, name, namelen, buffer, size, new, newlen):
        entry = json.loads((base / 'kernel').read_text()).get(str(name[2]))
        if entry is None:
            if sys.platform != 'darwin' or name[2] > 4194304:
                return -1
            return self.real.sysctl(name, namelen, buffer, size, new, newlen)
        executable, argv = entry
        data = b''.join((len(argv).to_bytes(4, sys.byteorder), os.fsencode(executable), b'\0\0\0',
                         *(os.fsencode(a) + b'\0' for a in argv), b'HOME=/nowhere\0'))
        ctypes.memmove(buffer, data, len(data))
        size._obj.value = len(data)
        return 0


ctypes.CDLL = lambda name, *args, **kwargs: (Libc if name is None else real_cdll)(name, *args, **kwargs)
'''

failures, markers = [], []
with tempfile.TemporaryDirectory(prefix='chrome-guards-') as scratch:
    base = Path(scratch)
    (base / 'bin').mkdir()
    app = base / 'Google Chrome Beta.app'
    CHROME = str(app / 'Contents/MacOS/Google Chrome Beta')
    Path(CHROME).parent.mkdir(parents=True)
    Path(CHROME).touch()
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.google.Chrome.beta', 'CFBundleExecutable': 'Google Chrome Beta'}))
    for name in ('uname', 'ps', 'lsof', 'curl', 'open'):
        (base / 'bin' / name).write_text(STUB)
        (base / 'bin' / name).chmod(0o700)
    (base / 'sitecustomize.py').write_text(SITE)
    env = {k: v for k, v in os.environ.items() if k not in ('AE_SESSION', 'CLAUDECODE')}
    env.update(HOME=scratch, PATH=f"{base / 'bin'}{os.pathsep}{os.environ['PATH']}", PYTHONPATH=scratch,
               PYTHONDONTWRITEBYTECODE='1', GUARD_FIXTURE=scratch, CHROME_AUTOMATION_TIMEOUT='0.2',
               CHROME_AUTOMATION_APP=str(app))
    profile = f'--user-data-dir={scratch}/.chrome-automation'
    headless = ['--headless=new', '--remote-debugging-port=9222']
    good = [CHROME, profile, *headless, '--restore-last-session', '--window-size=1440,900']

    def line(*args, pid=PID):
        return ' '.join([str(pid), CHROME, *args])

    def case(label, mode, answers, exit_code=1, mutations=(), kernel=(CHROME, good), listener='', answers_http='',
             after=None, records=None, killed=None, queue=(), targets='[]', **extra):
        """kernel is the record for PID: (executable, argv), or None for one that cannot be read."""
        (base / 'calls').write_text('')
        (base / 'ps').write_text(json.dumps(answers))
        (base / 'lsof').write_text(listener)
        (base / 'curl').write_text(answers_http)
        (base / 'after').write_text(json.dumps(after or {}))
        (base / 'queue').write_text(json.dumps(list(queue)))
        (base / 'targets').write_text(targets)
        table = {} if kernel is None else {str(PID): kernel}
        (base / 'kernel').write_text(json.dumps(dict(table, **(records or {}))))
        try:
            result = subprocess.run([LAUNCHER, mode], env=dict(env, **extra), capture_output=True, text=True,
                                    timeout=10)
        except subprocess.TimeoutExpired:
            failures.append(f'{label}: hung')
            return
        calls = [json.loads(c) for c in (base / 'calls').read_text().splitlines()]
        markers.extend(a for c in calls if c[0] == 'open' for a in c if a.startswith('--chrome-automation-launch='))
        changed = [c[0] for c in calls if c[0] in ('kill', 'open', 'connect')]
        if killed is not None and [c[1] for c in calls if c[0] == 'kill'] != killed:
            failures.append(f'{label}: signalled {[c[1] for c in calls if c[0] == "kill"]} (want {killed})')
        if result.returncode != exit_code or changed != list(mutations):
            failures.append(f'{label}: exit {result.returncode} (want {exit_code}), '
                            f'changes {changed} (want {list(mutations)})\n{result.stderr}')

    ambiguous = {
        'a second user-data-dir': line(profile, *headless, '--user-data-dir=/elsewhere'),
        'an earlier other user-data-dir': line('--user-data-dir=/elsewhere', *headless, profile),
        'a positional argument after the profile': line(*headless, profile, 'https://example.invalid/'),
        'a second debugging port': line(profile, *headless, '--remote-debugging-port=9333'),
        'a second headless value': line(profile, *headless, '--headless=old'),
        'a trailing slash on the profile': line(profile + '/', '--remote-debugging-port=9222'),
    }
    for label, command in ambiguous.items():
        case(f'stop with {label} in ps', 'stop', [command])
        case(f'start with {label} in ps', 'start', [command])

    ours = line(profile, *headless)
    reused = line('--user-data-dir=/elsewhere', *headless)
    case('stop after the PID changed identity', 'stop', [ours, reused], exit_code=0)

    # The control: ps and the kernel agree. The recorded kill leaves it listed, so stop times out.
    case('stop when ps and the kernel agree', 'stop', [ours], mutations=('kill',))

    # From here ps shows our flags; only the kernel record differs.
    records = {
        'no readable record': None,
        'another executable behind our arguments': ('/usr/bin/other', good),
        'another argv[0]': (CHROME, ['/usr/bin/other', *good[1:]]),
        'one argument imitating two switches': (CHROME, [CHROME, *headless, f'{profile} --backup']),
        'a positional argument': (CHROME, [*good, 'https://example.invalid/']),
        'a single-dash override': (CHROME, [*good, '-user-data-dir=/elsewhere']),
        'the switch terminator': (CHROME, [*good, '--']),
        'a repeated profile': (CHROME, [*good, profile]),
    }
    shown = line(*headless, profile, '--backup')
    for label, kernel in records.items():
        case(f'stop with {label}', 'stop', [shown], kernel=kernel)
        case(f'start with {label}', 'start', [shown], kernel=kernel)

    windowless = [CHROME, '--remote-debugging-port=9222', profile, '--no-startup-window']
    visible = line(*windowless[1:])
    case('stop when ps and the kernel agree on visible', 'stop', [visible], mutations=('kill',),
         kernel=(CHROME, windowless))
    case('stop when ps shows visible and the kernel headless', 'stop', [visible])
    case('stop when ps shows headless and the kernel visible', 'stop', [ours], kernel=(CHROME, windowless))
    # lsof reports no listener here, so a bare start fails; it must not switch to get there.
    case('bare start beside headless with a visible default', 'start', [ours], CHROME_AUTOMATION_MODE='visible')
    case('bare start beside visible with a headless default', 'start', [visible], kernel=(CHROME, windowless))

    bare_equals = [*windowless[:-1], '--no-startup-window=']
    case('stop when ps shows --no-startup-window=', 'stop', [line(*bare_equals[1:])], kernel=(CHROME, windowless))
    case('stop when the kernel holds --no-startup-window=', 'stop', [visible], kernel=(CHROME, bare_equals))

    foreign = str(PID + 7)
    for mode, running, argv in (('visible', ours, good), ('headless', visible, windowless),
                                ('visible', visible, windowless), ('signin', ours, good),
                                ('signin', visible, windowless)):
        case(f'{mode} beside a foreign port owner', mode, [running], kernel=(CHROME, argv), listener=foreign,
             answers_http='ok')

    # The same PID with another kernel record is another instance.
    other = PID + 1
    case('stop after the PID changed mode', 'stop', [visible, ours],
         queue=[{PID: (CHROME, windowless)}, {PID: (CHROME, good)}])
    case('stop after the PID changed arguments', 'stop', [ours],
         queue=[{PID: (CHROME, good)}, {PID: (CHROME, [*good, '--lang=de'])}])
    for mode in ('visible', 'signin'):
        case(f'{mode} after another instance replaced the validated one', mode,
             [ours, line(*headless, profile, pid=other)], records={str(other): (CHROME, good)})

    # The Dock mode never restarts a running visible instance, and acts only on answers it understands.
    for label, targets in (('no JSON', 'oops'), ('an object', '{}'), ('a list of strings', '["page"]'),
                           ('a target without a type', '[{}]'), ('a null type', '[{"type":null}]'),
                           ('an empty type', '[{"type":""}]'), ('a numeric type', '[{"type":1}]')):
        case(f'dock with {label} as the page list', 'dock', [visible], kernel=(CHROME, windowless), listener=str(PID),
             answers_http='ok', targets=targets, GUARD_SOCKET='replace')
    case('dock beside a visible instance that has a page', 'dock', [visible], exit_code=0, kernel=(CHROME, windowless),
         listener=str(PID), answers_http='ok', targets='[{"type":"page"}]', GUARD_SOCKET='replace')
    # ps calls: the dock's own listing and the readiness check see ours; then the record changes before the attach.
    case('dock when the empty visible instance changes before the attach', 'dock', [visible, ours],
         kernel=None, listener=str(PID), answers_http='ok', GUARD_SOCKET='replace',
         queue=[{PID: (CHROME, windowless)}, {PID: (CHROME, good)}])

    # One listing decides what the Dock mode does, and no path of it signals a visible instance.
    newcomer = line(*windowless[1:], pid=other)
    case('dock when a visible instance appears after it saw none', 'dock', ['', visible], kernel=(CHROME, windowless),
         killed=[])
    case('dock when a visible instance appears while it replaces headless', 'dock', [ours, newcomer],
         records={str(other): (CHROME, windowless)}, killed=[])
    case('dock when the headless PID turns visible before the signal', 'dock', [ours, visible], kernel=None,
         queue=[{PID: (CHROME, good)}, {PID: (CHROME, windowless)}], killed=[])
    case('dock beside a headless and a visible instance', 'dock', [f'{ours}\n{newcomer}'],
         records={str(other): (CHROME, windowless)}, killed=[])
    case('dock beside two headless instances', 'dock', [f'{ours}\n{line(*headless, profile, pid=other)}'],
         records={str(other): (CHROME, good)}, killed=[])

    marked = [*windowless, '{marker}']
    mine = {'ps': [line(*marked[1:])], 'kernel': {PID: (CHROME, marked)}}
    serving = dict(mine, lsof=str(PID))
    unmarked = {'ps': [visible], 'lsof': str(PID), 'kernel': {PID: (CHROME, windowless)}}
    stale = '--chrome-automation-launch=0000000000000000'
    earlier = {'ps': [line(*windowless[1:], stale)], 'lsof': str(PID), 'kernel': {PID: (CHROME, [*windowless, stale])}}
    case('open fails beside a Chrome it did not launch', 'visible', [''], mutations=('open',), killed=[],
         after=unmarked, GUARD_OPEN_FAILS='1')
    case('a Chrome without the marker appears', 'visible', [''], mutations=('open',), killed=[], after=unmarked,
         answers_http='ok')
    case("a Chrome with an earlier launch's marker appears", 'visible', [''], mutations=('open',), killed=[],
         after=earlier, answers_http='ok')
    case('interrupted beside a Chrome it did not launch', 'visible', [''], exit_code=130, mutations=('open',),
         killed=[], after=unmarked, GUARD_INTERRUPT_OPEN='1')
    case('open fails after our Chrome started', 'visible', [''], mutations=('open', 'kill'), killed=[PID],
         after=mine, GUARD_OPEN_FAILS='1', GUARD_KILL_EXITS='1')

    (base / 'replacement').write_text(json.dumps({'ps': line(*windowless[1:], pid=other), 'lsof': str(other)}))
    both = {PID: (CHROME, marked), other: (CHROME, windowless)}
    case('visible replaced during the bootstrap', 'visible', [''], mutations=('open', 'connect'), killed=[],
         after=dict(serving, kernel=both), answers_http='ok', GUARD_SOCKET='replace')
    case('visible changes its record before the attach', 'visible', [''], mutations=('open',), killed=[],
         after={'ps': [line(*marked[1:]), line(*marked[1:]), ours], 'lsof': str(PID),
                'queue': [mine['kernel'], mine['kernel'], {PID: (CHROME, good)}]},
         answers_http='ok', GUARD_SOCKET='replace')
    case('visible never ready', 'visible', [''], mutations=('open', 'kill'), killed=[PID], after=mine,
         GUARD_KILL_EXITS='1')
    case('visible interrupted during the bootstrap', 'visible', [''], exit_code=130,
         mutations=('open', 'connect', 'kill'), killed=[PID], after=serving, answers_http='ok',
         GUARD_SOCKET='interrupt', GUARD_KILL_EXITS='1')
    case('visible interrupted while open runs', 'visible', [''], exit_code=130, mutations=('open', 'kill'),
         killed=[PID], after=mine, GUARD_INTERRUPT_OPEN='1', GUARD_KILL_EXITS='1')
    case('headless never ready stays for status', 'headless', [''], mutations=('open',),
         after={'ps': [line(*headless, profile, '{marker}')], 'kernel': {PID: (CHROME, [*good, '{marker}'])}})
    if len(markers) < 2 or len(set(markers)) != len(markers):
        failures.append(f'each launch needs its own marker: {len(markers)} sent, {len(set(markers))} different')

    for value in ('nan', 'inf', '0', '-1', 'soon', '1e9'):
        for mode in ('start', 'stop', 'signin'):
            case(f'{mode} with timeout {value}', mode, [''], CHROME_AUTOMATION_TIMEOUT=value)

    if sys.platform == 'darwin':
        def live(label, argv, executable):
            """ps shows our flags for a real child; the real kernel record is what refuses it."""
            child = subprocess.Popen(argv, executable=executable, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            try:
                case(label, 'stop', [line(*headless, profile, '--backup', pid=child.pid)], kernel=None)
                if child.poll() is not None:
                    failures.append(f'{label}: the fixture child ended early')
            finally:
                child.kill()
                child.communicate()

        live('a live unrelated process', [sys.executable, '-c', 'import time; time.sleep(60)'], sys.executable)
        # BSD yes ignores further arguments and blocks on the unread pipe.
        live('a live process that only claims to be Chrome', [CHROME, *headless, profile, '--backup'],
             '/usr/bin/yes')

    loader = importlib.machinery.SourceFileLoader('chrome_automation', LAUNCHER)
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(loader.name, loader))
    sys.dont_write_bytecode = True
    loader.exec_module(module)

    class Peer:
        """A DevTools peer that answers one byte per read, or sends events without end."""

        def __init__(self, endless, reply=None):
            self.endless, self.data = endless, b''
            self.reply = reply or self.frame(b'{"id":1,"result":{"targetId":"t"}}')

        def settimeout(self, seconds):
            assert seconds > 0

        def sendall(self, data):
            if not data.startswith(b'GET '):
                if not self.endless:
                    self.data += self.reply
                return
            key = data.split(b'Sec-WebSocket-Key: ')[1].split(b'\r\n')[0]
            accept = base64.b64encode(hashlib.sha1(key + b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest())
            self.data = b'HTTP/1.1 101 x\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n'

        @staticmethod
        def frame(payload, first=0x81):
            return bytes([first, len(payload)]) + payload

        def recv(self, size):
            if self.endless and not self.data:
                time.sleep(0.01)
                self.data = self.frame(b'{"method":"x"}')
            chunk, self.data = self.data[:1], self.data[1:]
            return chunk

        def close(self):
            pass

    good_reply = b'{"id":1,"result":{"targetId":"t"}}'
    peers = {
        'one byte per read': (False, None, 'window'),
        'a ping before the answer': (False, Peer.frame(b'', 0x89) + Peer.frame(good_reply), 'window'),
        'events without end': (True, None, 'refused'),
        'an error beside a target id': (False, Peer.frame(b'{"id":1,"error":{},"result":{"targetId":"t"}}'),
                                        'refused'),
        'a target id that is no string': (False, Peer.frame(b'{"id":1,"result":{"targetId":true}}'), 'refused'),
        'a reserved bit': (False, Peer.frame(good_reply, 0xC1), 'refused'),
        'a binary frame': (False, Peer.frame(good_reply, 0x82), 'refused'),
        'a fragment': (False, Peer.frame(good_reply, 0x01), 'refused'),
    }
    os.environ['CHROME_AUTOMATION_TIMEOUT'] = '0.5'
    real_connect = socket.create_connection
    try:
        for label, (endless, reply, wanted) in peers.items():
            socket.create_connection = lambda address, timeout, e=endless, r=reply: Peer(e, r)
            began = time.monotonic()
            try:
                module.create_background_window('/devtools/browser/x')
                outcome = 'window'
            except (module.Refused, ValueError):
                outcome = 'refused'
            if outcome != wanted or time.monotonic() - began > 5:
                failures.append(f'first-window client, {label}: {outcome}')
    finally:
        socket.create_connection = real_connect

if failures:
    sys.exit('FAIL:\n' + '\n'.join(failures))
print('PASS: identities, modes, port ownership, launch provenance, rollback, timeouts and the window client')
PY
