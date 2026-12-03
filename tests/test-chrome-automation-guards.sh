#!/bin/sh
# Fail-closed guards of bin/chrome-automation, offline: every external command is
# a stub, os.kill is only recorded and the kernel's process record is faked at
# ctypes.CDLL(None), so no process is signalled or launched.
#
# Requirement: only a process that is unambiguously our headless Chrome may be
# signalled, its identity is checked again right before the signal, another
# holder of the profile is never started over, and a nonsense timeout is refused
# before anything changes. ps joins arguments with spaces, so the kernel's record
# (executable, and arguments with their real boundaries) must agree, and a record
# that cannot be read makes nothing ours. On macOS some cases also read the real
# kernel record of harmless children of this test.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
python3 - "$ROOT/bin/chrome-automation" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

LAUNCHER = sys.argv[1]
CHROME = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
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
    answers = json.loads((base / 'ps').read_text())
    # One answer per call; the last one repeats.
    print(answers.pop(0) if len(answers) > 1 else answers[0])
    (base / 'ps').write_text(json.dumps(answers))
elif name in ('lsof', 'curl'):
    sys.exit(1)
'''

SITE = r'''
import ctypes, json, os, sys
from pathlib import Path

base = Path(os.environ['GUARD_FIXTURE'])


def record(pid, signum):
    with (base / 'calls').open('a') as log:
        log.write(json.dumps(['kill', pid]) + '\n')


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

failures = []
with tempfile.TemporaryDirectory(prefix='chrome-guards-') as scratch:
    base = Path(scratch)
    (base / 'bin').mkdir()
    for name in ('uname', 'ps', 'lsof', 'curl', 'open'):
        (base / 'bin' / name).write_text(STUB)
        (base / 'bin' / name).chmod(0o700)
    (base / 'sitecustomize.py').write_text(SITE)
    env = {k: v for k, v in os.environ.items() if k not in ('AE_SESSION', 'CLAUDECODE')}
    env.update(HOME=scratch, PATH=f"{base / 'bin'}{os.pathsep}{os.environ['PATH']}", PYTHONPATH=scratch,
               PYTHONDONTWRITEBYTECODE='1', GUARD_FIXTURE=scratch, CHROME_AUTOMATION_TIMEOUT='0.2')
    profile = f'--user-data-dir={scratch}/.chrome-automation'
    headless = ['--headless=new', '--remote-debugging-port=9222']
    good = [CHROME, profile, *headless, '--restore-last-session', '--window-size=1440,900']

    def line(*args, pid=PID):
        return ' '.join([str(pid), CHROME, *args])

    def case(label, mode, answers, exit_code=1, mutations=(), kernel=(CHROME, good), **extra):
        """kernel is the record for PID: (executable, argv), or None for one that cannot be read."""
        (base / 'calls').write_text('')
        (base / 'ps').write_text(json.dumps(answers))
        (base / 'kernel').write_text(json.dumps({} if kernel is None else {str(PID): kernel}))
        try:
            result = subprocess.run([LAUNCHER, mode], env=dict(env, **extra), capture_output=True, text=True,
                                    timeout=10)
        except subprocess.TimeoutExpired:
            failures.append(f'{label}: hung')
            return
        calls = [json.loads(c) for c in (base / 'calls').read_text().splitlines()]
        changed = [c[0] for c in calls if c[0] in ('kill', 'open')]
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

if failures:
    sys.exit('FAIL:\n' + '\n'.join(failures))
print('PASS: ambiguous identities, kernel record, identity recheck and timeout validation')
PY
