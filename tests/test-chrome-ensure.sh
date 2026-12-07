#!/bin/sh
# Offline acceptance of the real launcher with a simulated macOS process table,
# Launch Services, DevTools endpoint and kernel process records. No real app runs.
set -eu
ROOT=${1:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1]).resolve()
launcher = root / 'bin/chrome-automation'

HOST = r'''
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from unittest.mock import patch

source = importlib.machinery.SourceFileLoader('host_launcher', os.environ['LAUNCHER'])
spec = importlib.util.spec_from_loader(source.name, source)
module = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
source.exec_module(module)
home = Path(os.environ['HOME'])
headless = Path(sys.argv[0]).name == 'chrome-headless'
port = 9223 if headless else 9222
channel = 'Dev' if headless else 'Beta'
app = home / f'Applications/Google Chrome {channel}.app'
exe = str(app / f'Contents/MacOS/Google Chrome {channel}')
profile = f'--user-data-dir={home}/.chrome-automation' + ('-headless' if headless else '')
port_flag = f'--remote-debugging-port={port}'
processes = home / 'processes.json'
listener = home / 'listener'
mode = '--headless=new' if headless else '--no-startup-window'


def rows():
    return json.loads(processes.read_text())


def output(args, code=0, text=''):
    return subprocess.CompletedProcess(args, code, text, '')


def log(*event):
    with (home / 'events').open('a') as file:
        file.write(json.dumps(event) + '\n')


def run(*args):
    name = Path(args[0]).name
    if name == 'uname':
        return output(args, text=os.environ.get('FIXTURE_OS', 'Darwin') + '\n')
    if name == 'ps':
        return output(args, text=''.join(f'{pid} {" ".join(argv)}\n' for pid, argv in rows().items()))
    if name == 'lsof':
        assert f'-iTCP:{port}' in args, args
        return output(args, text=listener.read_text()) if listener.exists() else output(args, 1)
    if name == 'curl':
        url = args[-1]
        if url == f'http://127.0.0.1:{port}/json/version':
            value = {'webSocketDebuggerUrl': f'ws://127.0.0.1:{port}/devtools/browser/test'}
        elif url == f'http://127.0.0.1:{port}/json/list':
            value = [{'type': 'page'}]
        else:
            raise AssertionError(f'unexpected DevTools endpoint {url}')
        return output(args, text=json.dumps(value)) if listener.exists() else output(args, 7)
    if name == 'open':
        log(*args)
        assert not rows() and not listener.exists(), 'opened over an existing process or port'
        assert str(app) in args and profile in args and port_flag in args and mode in args, args
        if not headless:
            switches = ''.join(arg.removeprefix('-') for arg in args[1:args.index(str(app))])
            assert 'g' in switches and 'n' not in switches, args
        chrome_args = args[args.index('--args') + 1:]
        time.sleep(0.25)  # Keep the first request in flight while the second enters.
        pending = home / 'next-processes.json'
        pending.write_text(json.dumps({'410001': [exe, *chrome_args]}))
        pending.replace(processes)
        listener.write_text('410001\n')
        return output(args)
    raise AssertionError(f'unexpected host command {args}')


def record(pid):
    result = rows().get(str(pid))
    return (result[0], result) if result is not None else None


def create_window(path):
    if os.environ.get('FIXTURE_SLOW_WINDOW'):
        (home / 'window-pending').touch()
        time.sleep(0.65)
    log('background-window', path)


with patch.object(module, 'run', run), patch.object(module, 'kernel_record', record), \
     patch.object(module.os, 'kill', lambda pid, sig: log('signal', pid, sig)), \
     patch.object(module, 'create_background_window', create_window):
    sys.exit(module.main(sys.argv[1:], sys.argv[0]))
'''


with tempfile.TemporaryDirectory(prefix='chrome-ensure-') as scratch:
    home = Path(scratch)
    env = dict(os.environ, HOME=scratch, LAUNCHER=str(launcher), AE_SESSION='offline-chrome-mcp',
               CLAUDECODE='1', CHROME_AUTOMATION_TIMEOUT='1.5', CHROME_AUTOMATION_MODE='headless')
    for key in ('CHROME_AUTOMATION_APP', 'CHROME_HEADLESS_APP', 'PYTHONPATH'):
        env.pop(key, None)
    bins, apps = {}, {}
    for channel, word, app_var in [('Beta', 'chrome-automation', 'CHROME_AUTOMATION_APP'),
                                   ('Dev', 'chrome-headless', 'CHROME_HEADLESS_APP')]:
        name = f'Google Chrome {channel}'
        app = home / f'Applications/{name}.app'
        (app / 'Contents').mkdir(parents=True)
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleExecutable': name}))
        env[app_var] = str(app)
        bins[channel] = home / word
        bins[channel].write_text(f'#!{sys.executable}\n{HOST}')
        bins[channel].chmod(0o700)
        apps[channel] = str(app / f'Contents/MacOS/{name}')

    state = home / '.local/state/chrome-automation'
    state.mkdir(parents=True)
    paused = state / 'paused'
    processes = home / 'processes.json'
    listener = home / 'listener'
    event_path = home / 'events'
    beta = apps['Beta']
    profile = f'--user-data-dir={home}/.chrome-automation'
    ours = {'410001': [beta, profile, '--remote-debugging-port=9222', '--no-startup-window']}
    foreign = {'410002': [str(home / 'Applications/Google Chrome.app/Contents/MacOS/Google Chrome'), profile]}
    plain = {'410003': [beta]}

    def scenario(rows=None, *, pid=None, pause=False):
        processes.write_text(json.dumps(rows or {}))
        for path in (paused, listener, home / 'window-pending'):
            path.unlink(missing_ok=True)
        if pause:
            paused.touch()
        if pid is not None:
            listener.write_text(f'{pid}\n')
        event_path.write_text('')

    def actions():
        return [json.loads(line)[0] for line in event_path.read_text().splitlines()]

    def command(channel='Beta', word='ensure', *, code=0, diagnostic=None, **extra_env):
        finished = subprocess.run([bins[channel], word], env=dict(env, **extra_env),
                                  text=True, capture_output=True, timeout=6)
        text = f'{finished.stdout}{finished.stderr}'
        assert finished.returncode == code, f'{channel} {word}: want exit {code}, got {finished.returncode}: {text}'
        if diagnostic is not None:
            assert diagnostic.casefold() in text.casefold(), (diagnostic, text)
        return text

    failures = []

    def verify(name, test):
        try:
            test()
        except AssertionError as error:
            failures.append(f'FAIL: {name}: {error}')
        else:
            print(f'PASS: {name}')

    def concurrent(*, wait_for_listener):
        scenario()
        launched_env = dict(env, FIXTURE_SLOW_WINDOW='1') if wait_for_listener else env
        with subprocess.Popen([bins['Beta'], 'ensure'], env=launched_env, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as first:
            try:
                deadline = time.monotonic() + 4
                milestone = home / 'window-pending' if wait_for_listener else event_path
                while first.poll() is None and time.monotonic() < deadline:
                    if milestone.exists() and (wait_for_listener or milestone.read_text()):
                        break
                    time.sleep(0.01)
                if 'open' in actions():
                    if wait_for_listener:
                        assert listener.exists() and milestone.exists() and 'background-window' not in actions(), actions()
                    command()
                    assert 'background-window' in actions(), 'second ensure returned before the background window existed'
                first_output = first.communicate(timeout=6)
                assert first.returncode == 0, first_output
                assert actions() == ['open', 'background-window'], actions()
            finally:
                if first.poll() is None:
                    first.kill()
                    first.wait(timeout=6)

    verify('two seat ensures start Beta once, visibly and without activation',
           lambda: concurrent(wait_for_listener=False))
    verify('a serving port does not complete ensure while the background window is opening',
           lambda: concurrent(wait_for_listener=True))

    def refusal(rows, pid, pause, diagnostic):
        scenario(rows, pid=pid, pause=pause)
        command(code=1, diagnostic=diagnostic)
        assert not actions(), actions()

    verify('paused and down remains down', lambda: refusal(None, None, True, 'paus'))
    verify('our Beta must serve before ensure reports success', lambda: refusal(ours, None, False, '9222'))
    verify('foreign listener is untouched while our Beta is running', lambda: refusal(ours, 410004, False, '410004'))
    verify('foreign listener is untouched while our Beta is down', lambda: refusal(None, 410004, False, '410004'))
    verify('foreign profile holder is untouched', lambda: refusal(foreign, None, False, '410002'))
    verify('plain Beta is untouched and owner gets a Cmd+Q diagnostic',
           lambda: refusal(plain, None, False, 'Cmd+Q'))

    def paused_but_ready():
        scenario(ours, pid=410001, pause=True)
        command()
        assert paused.exists() and not actions(), actions()

    verify('a serving Beta remains usable with a stale pause', paused_but_ready)

    def dev():
        scenario()
        command('Dev')
        command('Dev')
        assert actions() == ['open'], actions()

    verify('ensure starts Dev once in headless mode on 9223', dev)

    def linux_attach():
        scenario()
        for channel in ('Beta', 'Dev'):
            command(channel, FIXTURE_OS='Linux')
        assert not actions(), actions()

    verify('both ensure commands preserve the pre-existing Linux attach path', linux_attach)

    def retired_watch():
        scenario()
        command(word='watch', code=2)
        assert not actions(), actions()

    verify('the keep-alive watch command is retired', retired_watch)
    if failures:
        sys.exit('\n'.join(failures))
PY
