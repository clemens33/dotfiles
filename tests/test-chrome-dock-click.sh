#!/bin/sh
# Offline acceptance of Dock-click conversion. No real app, listener, signal or
# host process table participates. The launcher and its filesystem lock are real.
set -eu
ROOT=${1:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT" <<'PY'
import fcntl
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time

launcher = Path(sys.argv[1]).resolve() / 'bin/chrome-automation'
stray_pid, watch_pid = 4200101, 4200102
clock = 1_800_000_000

HOST = r'''
from contextlib import ExitStack
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time
from unittest.mock import patch

source = importlib.machinery.SourceFileLoader('host_launcher', os.environ['FIXTURE_LAUNCHER'])
spec = importlib.util.spec_from_loader(source.name, source)
module = importlib.util.module_from_spec(spec)
source.exec_module(module)
home = Path(os.environ['HOME'])
data = home / 'fixture.json'
app = home / 'Applications/Google Chrome Beta.app'
exe = str(app / 'Contents/MacOS/Google Chrome Beta')
stray_pid, watch_pid = 4200101, 4200102
clock = 1_800_000_000
kernel_reads = {}


def state():
    return json.loads(data.read_text())


def put_state(s):
    pending = home / f'fixture-{os.getpid()}.json'
    pending.write_text(json.dumps(s))
    pending.replace(data)


def log(*event):
    with (home / 'events').open('a') as file:
        file.write(json.dumps(event) + '\n')


def run(*args):
    args = list(args)
    name = Path(args[0]).name
    s = state()

    def output(code=0, text=''):
        return subprocess.CompletedProcess(args, code, text, '')

    if name == 'uname':
        return output(text='Darwin\n')
    if name == 'ps':
        if sys.argv[1:] == ['ensure']:
            (home / 'ensure-entered').touch()
        return output(text=''.join(
            f'{pid} {" ".join(item["argv"])}\n' for pid, item in s['processes'].items()
        ))
    if name == 'lsof':
        assert '-iTCP:9222' in args, args
        (home / 'port-checked').touch()
        owner = s['listener']
        return output(text=f'{owner}\n') if owner else output(1)
    if name == 'curl':
        if not s['listener']:
            return output(7)
        if args[-1].endswith('/json/version'):
            return output(text=json.dumps({
                'webSocketDebuggerUrl': 'ws://127.0.0.1:9222/devtools/browser/test',
            }))
        if args[-1].endswith('/json/list'):
            return output(text=json.dumps([{'type': 'page'}]))
        raise AssertionError(f'unexpected DevTools endpoint {args}')
    if name == 'open':
        log('open', args[1:])
        assert '--args' in args, 'a bare application open may relaunch Beta after Cmd+Q'
        if s['launch_fails']:
            return output(1)
        assert str(stray_pid) not in s['processes'], 'opened before the stray exited'
        assert not s['listener'], 'opened over an existing listener'
        assert str(app) in args and '--remote-debugging-port=9222' in args, args
        assert f'--user-data-dir={home}/.chrome-automation' in args, args
        assert not any(arg.startswith('--headless') for arg in args), args
        argv = args[args.index('--args') + 1:]
        s['processes'][str(watch_pid)] = {'argv': [exe, *argv], 'born': clock}
        s['listener'] = watch_pid
        put_state(s)
        return output()
    raise AssertionError(f'unexpected host command {args}')


def kill(pid, number):
    s = state()
    item = s['processes'].get(str(pid))
    log('signal', pid, int(number), kernel_reads.get(pid, 0), module.time.monotonic())
    if item is None:
        raise ProcessLookupError(pid)
    (home / 'signal-attempted').touch()
    if s['gone_on_signal'] or not s['ignore_term'] or int(number) == 9:
        del s['processes'][str(pid)]
        if s['listener'] == pid:
            s['listener'] = None
        put_state(s)
    if s['gone_on_signal']:
        raise ProcessLookupError(pid)
    if os.environ.get('FIXTURE_HOLD_SIGNAL'):
        (home / 'signal-complete').touch()
        deadline = time.monotonic() + 4
        while not (home / 'allow-conversion').exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (home / 'allow-conversion').exists(), 'fixture did not release the signal boundary'


def process_birth(pid):
    s = state()
    item = s['processes'].get(str(pid))
    if item is None:
        return None
    if pid == stray_pid and s['replace_birth'] and (home / 'port-checked').exists():
        return (item['born'], 1)
    return (item['born'], 0)


def kernel_record(pid):
    s = state()
    item = s['processes'].get(str(pid))
    if item is None:
        return None
    kernel_reads[pid] = kernel_reads.get(pid, 0) + 1
    swap = s['replace_kernel_record']
    after = s['replace_kernel_after']
    if pid == stray_pid and swap is not None and (home / after).exists():
        item = swap
    argv = item['argv']
    return item.get('executable', argv[0]), argv


def launch_events():
    s = state()
    for pid in s['launch_events']:
        if pid == 'quit':
            current = state()
            del current['processes'][str(watch_pid)]
            current['listener'] = None
            put_state(current)
        else:
            yield pid


class Clock:
    elapsed = 0

    def time(self):
        return clock + self.elapsed

    def monotonic(self):
        return self.elapsed if os.environ.get('FIXTURE_VIRTUAL_TIME') else time.monotonic()

    def sleep(self, seconds):
        if os.environ.get('FIXTURE_VIRTUAL_TIME'):
            self.elapsed += seconds
        else:
            time.sleep(seconds)

    def __getattr__(self, name):
        return getattr(time, name)


def window(path):
    assert path == '/devtools/browser/test', path
    log('background-window')


def activate_watch(pid):
    assert pid == watch_pid and state()['listener'] == watch_pid, 'activated a non-watch process'
    log('activate', pid)
    return True


def unexpected(*args, **kwargs):
    raise AssertionError(f'unexpected host operation {args}')


with ExitStack() as patches:
    for name, simulated in (
        ('run', run), ('launch_events', launch_events), ('process_birth', process_birth),
        ('kernel_record', kernel_record), ('time', Clock()), ('create_background_window', window),
        ('activate_watch', activate_watch),
    ):
        if hasattr(module, name):
            patches.enter_context(patch.object(module, name, simulated))
    patches.enter_context(patch.object(os, 'kill', kill))
    patches.enter_context(patch.object(subprocess, 'run', unexpected))
    patches.enter_context(patch.object(subprocess, 'Popen', unexpected))
    patches.enter_context(patch.object(socket, 'create_connection', unexpected))
    sys.exit(module.main(sys.argv[1:], str(source.path)))
'''

with tempfile.TemporaryDirectory(prefix='chrome-dock-click-') as scratch:
    home = Path(scratch)
    app = home / 'Applications/Google Chrome Beta.app'
    exe = str(app / 'Contents/MacOS/Google Chrome Beta')
    foreign_profile = str(home / '.plain-beta-other')
    watch_args = [exe, f'--user-data-dir={home}/.chrome-automation',
                  '--remote-debugging-port=9222', '--no-startup-window']
    (app / 'Contents/MacOS').mkdir(parents=True)
    Path(exe).touch(mode=0o755)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.google.Chrome.beta',
        'CFBundleExecutable': 'Google Chrome Beta',
    }))
    state = home / '.local/state/chrome-automation'
    state.mkdir(parents=True)
    pause_file = state / 'paused'
    events_file = home / 'events'
    data = home / 'fixture.json'
    env = dict(os.environ, HOME=scratch, FIXTURE_LAUNCHER=str(launcher), CHROME_AUTOMATION_APP=str(app),
               CHROME_AUTOMATION_TIMEOUT='2')
    for key in ('AE_SESSION', 'CLAUDECODE', 'CHROME_AUTOMATION_MODE', 'PYTHONPATH',
                'FIXTURE_VIRTUAL_TIME', 'FIXTURE_HOLD_SIGNAL'):
        env.pop(key, None)

    def app_exe(name):
        return str(home / f'Applications/{name}.app/Contents/MacOS/{name}')

    def record(*argv, born=clock - 1, **fields):
        return {'argv': list(argv), 'born': born, **fields}

    def config(processes=None, *, listener=None, pause=False, launches=(stray_pid,),
               replacement=None, replace_birth=False, replace_after='port-checked',
               ignore_term=False, launch_fails=False, gone_on_signal=False):
        data.write_text(json.dumps({
            'processes': processes or {},
            'listener': listener,
            'launch_events': launches,
            'replace_kernel_record': replacement,
            'replace_kernel_after': replace_after,
            'replace_birth': replace_birth,
            'ignore_term': ignore_term,
            'launch_fails': launch_fails,
            'gone_on_signal': gone_on_signal,
        }))
        events_file.write_text('')
        pause_file.unlink(missing_ok=True)
        for name in ('allow-conversion', 'signal-complete', 'signal-attempted', 'ensure-entered', 'port-checked'):
            (home / name).unlink(missing_ok=True)
        if pause:
            pause_file.touch()

    def events(kind=None):
        rows = [json.loads(line) for line in events_file.read_text().splitlines()]
        return [row for row in rows if row[0] == kind] if kind else rows

    def argv(*words):
        return [sys.executable, '-I', '-B', '-c', HOST, *words]

    def invoke(*words, as_seat=False, virtual_time=False):
        environment = dict(env)
        if as_seat:
            environment['AE_SESSION'] = 'fixture-seat'
        if virtual_time:
            environment['FIXTURE_VIRTUAL_TIME'] = '1'
        return subprocess.run(argv(*words), env=environment, capture_output=True, text=True, timeout=8)

    def no_crash(result):
        detail = f'{result.stdout}{result.stderr}'
        assert result.returncode in (0, 1) and 'Traceback' not in detail, detail
        return detail

    def check_converted():
        rows = events('signal')
        assert len(rows) == 1, rows
        assert rows[0][1:3] == [stray_pid, signal.SIGTERM], rows
        assert rows[0][3] >= 2, 'missing immediate kernel recheck before signalling'
        launches = events('open')
        assert len(launches) == 1, launches
        args = launches[0][1]
        opening = args[:args.index('--args')]
        switches = ''.join(arg.removeprefix('-') for arg in opening if arg.startswith('-'))
        assert 'n' not in switches, f'conversion bypassed LaunchServices single-instance handling: {args}'
        assert events('activate') == [['activate', watch_pid]], f'no exact watch activation: {events()}'
        assert json.loads(data.read_text())['listener'] == watch_pid
        assert not pause_file.exists(), 'successful Dock conversion kept the explicit stop pause'

    failures = []

    def verify(name, test):
        try:
            test()
        except (AssertionError, KeyError, subprocess.TimeoutExpired) as error:
            failures.append(f'FAIL: {name}: {error}')
        else:
            print(f'PASS: {name}')

    def unconverted():
        config({stray_pid: record(exe)})
        result = invoke('ensure', as_seat=True)
        assert result.returncode == 1 and 'Cmd+Q' in result.stderr, result.stderr
        assert not events(), events()

    verify('baseline seat ensure refuses plain Chrome Beta and signals nothing', unconverted)

    def fresh(*, paused=False):
        config({stray_pid: record(exe)}, pause=paused)
        result = invoke('dockclick')
        detail = no_crash(result)
        check_converted()
        assert 'converted' in detail.lower() and str(stray_pid) in detail and str(watch_pid) in detail, detail
        seat = invoke('ensure', as_seat=True)
        assert seat.returncode == 0, (seat.stdout, seat.stderr)
        check_converted()

    def untouched(processes, *, listener=None, launches=(stray_pid,), **options):
        config(processes, listener=listener, launches=launches, **options)
        no_crash(invoke('dockclick'))
        assert not events(), events()
        assert json.loads(data.read_text())['processes'] == {str(pid): entry for pid, entry in processes.items()}

    def old():
        old_beta = {stray_pid: record(exe, born=clock - 120)}
        for launches in ((), (stray_pid,)):
            untouched(old_beta, launches=launches)
            seat = invoke('ensure', as_seat=True)
            assert seat.returncode == 1 and 'Cmd+Q' in seat.stderr, seat.stderr

    def protected():
        for name in ('Google Chrome', 'Google Chrome Dev', 'Google Chrome Canary'):
            untouched({stray_pid: record(app_exe(name))})
        untouched({watch_pid: record(*watch_args)}, listener=watch_pid, launches=(watch_pid,))
        for flags in (
            (f'--user-data-dir={foreign_profile}',),
            ('--user-data-dir', foreign_profile),
            (f'-user-data-dir={foreign_profile}',),
            ('--type=renderer',),
        ):
            untouched({stray_pid: record(exe, *flags)})

    def wrong_bundle():
        info = app / 'Contents/Info.plist'
        original = info.read_bytes()
        try:
            stable = plistlib.loads(original)
            stable['CFBundleIdentifier'] = 'com.google.Chrome'
            info.write_bytes(plistlib.dumps(stable))
            untouched({stray_pid: record(exe)})
        finally:
            info.write_bytes(original)

    def reused():
        untouched({stray_pid: record(exe)}, replace_birth=True)

    def replaced_kernel():
        untouched({stray_pid: record(exe)},
                  replacement=record(exe, executable=app_exe('Google Chrome')))
        untouched({stray_pid: record(exe)},
                  replacement=record(exe, f'--user-data-dir={foreign_profile}'))

    def cmd_q():
        config({watch_pid: record(*watch_args)}, listener=watch_pid, launches=(watch_pid, 'quit'))
        no_crash(invoke('dockclick'))
        assert not events(), events()
        assert not json.loads(data.read_text())['processes']
        assert not json.loads(data.read_text())['listener']

    def failed_launch():
        config({stray_pid: record(exe)}, pause=True, launch_fails=True)
        no_crash(invoke('dockclick'))
        assert len(events('open')) == 1 and not events('activate'), events()
        assert pause_file.exists(), 'failed Dock conversion cleared the explicit stop pause'

    def foreign_use():
        untouched({stray_pid: record(exe)}, listener=4200103)
        untouched({stray_pid: record(exe), 4200103: record(app_exe('Google Chrome'), watch_args[1])})
        untouched({stray_pid: record(exe), 4200103: record(exe, born=clock - 120)})

    def quit_before_term():
        config({stray_pid: record(exe)}, gone_on_signal=True)
        no_crash(invoke('dockclick'))
        assert [row[1:3] for row in events('signal')] == [[stray_pid, signal.SIGTERM]], events()
        assert not events('open') and not events('activate'), events()

    def escalation():
        config({stray_pid: record(exe)}, ignore_term=True)
        no_crash(invoke('dockclick', virtual_time=True))
        stops = events('signal')
        assert [row[1:3] for row in stops] == [[stray_pid, signal.SIGTERM], [stray_pid, signal.SIGKILL]], stops
        assert stops[1][3] > stops[0][3], 'missing kernel recheck before SIGKILL'
        assert 0 < stops[1][4] - stops[0][4] <= 2.2, f'SIGTERM wait fell outside its configured bound: {stops}'
        assert len(events('open')) == 1 and events('activate') == [['activate', watch_pid]], events()

        config({stray_pid: record(exe)}, ignore_term=True, replace_after='signal-attempted',
               replacement=record(exe, executable=app_exe('Google Chrome')))
        no_crash(invoke('dockclick', virtual_time=True))
        assert [row[1:3] for row in events('signal')] == [[stray_pid, signal.SIGTERM]], events()
        assert not events('open') and not events('activate'), events()

    def wait_for(path, process):
        deadline = time.monotonic() + 4
        while not path.exists() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert path.exists(), f'{path.name} was not reached: {events()}'

    def concurrent():
        config({stray_pid: record(exe)})
        with subprocess.Popen(argv('dockclick'), env=dict(env, FIXTURE_HOLD_SIGNAL='1'),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as converter:
            try:
                wait_for(home / 'signal-complete', converter)
                with (state / 'lock').open('a+') as handle:
                    try:
                        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        pass
                    else:
                        raise AssertionError('conversion left the real ROLE.lock free after signalling')
                with subprocess.Popen(argv('ensure'), env=dict(env, AE_SESSION='fixture-seat'),
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as seat:
                    try:
                        wait_for(home / 'ensure-entered', seat)
                    finally:
                        (home / 'allow-conversion').touch()
                    seat_output = seat.communicate(timeout=6)
                    assert seat.returncode == 0, seat_output
                output = converter.communicate(timeout=6)
                assert converter.returncode in (0, 1) and not any('Traceback' in part for part in output), output
                check_converted()
            finally:
                (home / 'allow-conversion').touch()

    verify('fresh plain Beta converts to one frontmost watch browser', fresh)
    verify('a Dock click while paused converts and clears the pause', lambda: fresh(paused=True))
    verify('old plain Beta stays untouched and retains the seat refusal', old)
    verify('normal Chrome, Dev, Canary, watch and non-plain Beta stay untouched', protected)
    verify('a non-Beta bundle override never makes the process eligible', wrong_bundle)
    verify('PID reuse with identical arguments and a changed birth prevents any signal', reused)
    verify('kernel executable mismatch or new profile prevents any signal', replaced_kernel)
    verify('Cmd+Q on the watch browser causes no restart', cmd_q)
    verify('a failed replacement retains the pause', failed_launch)
    verify('a port conflict, profile conflict or second old stray prevents the conversion', foreign_use)
    verify('the browser stays down when the stray quits before the first signal', quit_before_term)
    verify('TERM timeout allows only bounded, revalidated escalation', escalation)
    verify('a concurrent seat ensure and Dock conversion share one watch launch', concurrent)

    if failures:
        sys.exit('\n'.join(failures))
PY
