#!/bin/sh
# Offline acceptance of the signed-in watch lifecycle through the launcher's CLI.
set -eu
ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/bin/chrome-automation" <<'PY'
import contextlib
import importlib.machinery
import importlib.util
import io
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

source = importlib.machinery.SourceFileLoader('watch_launcher', sys.argv[1])
spec = importlib.util.spec_from_loader(source.name, source)
launcher = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
source.exec_module(launcher)
WATCH_PID = 410001
OTHER_PID = 410002
PORT = '--remote-debugging-port=9222'
real_kill = os.kill


class Host:
    def __init__(self, base):
        self.home = base / 'home with a space'
        self.profile = f'--user-data-dir={self.home / ".chrome-automation"}'
        self.pause = self.home / '.local/state/chrome-automation/paused'
        self.app = self.home / 'Applications/Google Chrome Beta.app'
        info = self.app / 'Contents/Info.plist'
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'com.google.Chrome.beta',
                                         'CFBundleExecutable': 'Google Chrome Beta'}))
        self.beta = str(self.app / 'Contents/MacOS/Google Chrome Beta')
        self.receipt = base / 'watch-receipt'
        self.reset()

    def reset(self, *, processes=None, listener=None):
        self.processes = processes or {}
        self.listener = listener
        self.calls = []
        self.fail_next_ps = False
        self.native_click_during_open = False

    def run(self, *args):
        self.calls.append(args)
        name = Path(args[0]).name
        if name == 'uname':
            return subprocess.CompletedProcess(args, 0, 'Darwin\n', '')
        if name == 'ps':
            if self.fail_next_ps:
                self.fail_next_ps = False
                return subprocess.CompletedProcess(args, 1, '', 'fixture ps failure')
            listing = ''.join(f'{pid} {" ".join(argv)}\n' for pid, argv in self.processes.items())
            return subprocess.CompletedProcess(args, 0, listing, '')
        if name == 'lsof':
            output = f'{self.listener}\n' if self.listener else ''
            return subprocess.CompletedProcess(args, 0 if self.listener else 1, output, '')
        if name == 'curl':
            if args[-1].endswith('/json/list'):
                return subprocess.CompletedProcess(args, 0, '[{"id":"tab","type":"page"}]', '')
            return subprocess.CompletedProcess(args, 0, '{"webSocketDebuggerUrl":"ws://127.0.0.1:9222/devtools/browser/fixture"}', '')
        if name == 'open':
            delimiter = args.index('--args')
            flags = args[delimiter + 1:]
            if self.native_click_during_open:
                self.processes[OTHER_PID] = [self.beta]
                # Launch Services joins the native instance unless asked for a new one.
                opts = ''.join(arg.removeprefix('-') for arg in args[1:delimiter] if arg.startswith('-'))
                if 'n' not in opts:
                    return subprocess.CompletedProcess(args, 0, '', '')
            self.processes[WATCH_PID] = [self.beta, *flags]
            self.listener = WATCH_PID if PORT in flags else None
            if '-W' in args:
                # The external interactive process has quit when `open -W` returns.
                self.processes.pop(WATCH_PID)
            return subprocess.CompletedProcess(args, 0, '', '')
        if name == 'osascript':
            return subprocess.CompletedProcess(args, 0, '', '')
        raise AssertionError(f'unexpected external call {args}')

    def kernel_record(self, pid):
        if pid in self.processes:
            record = self.processes[pid]
            return record[0], record
        return None

    def kill(self, pid, signum):
        self.calls.append(('signal', pid, signum))
        assert pid == WATCH_PID, f'signalled a foreign process: {pid}'
        assert signum == signal.SIGTERM
        self.processes.pop(pid)
        self.listener = None

    def cdp_window(self, path):
        self.calls.append(('cdp_window', path))
        self.receipt.touch()

    def mutations(self):
        return [call for call in self.calls if Path(call[0]).name in ('open', 'signal', 'cdp_window')]

    def command(self, *words, rc=0, program='chrome-automation', **env):
        stdout, stderr = io.StringIO(), io.StringIO()
        launcher._BUNDLE.clear()
        with patch.dict(os.environ, env), contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            actual = launcher.main(words, program)
        output = stdout.getvalue() + stderr.getvalue()
        assert actual == rc, f'{words}: expected exit {rc}, got {actual}: {output}'
        return output

    def owned(self, headless=False):
        mode = '--headless=new' if headless else '--no-startup-window'
        return [self.beta, self.profile, PORT, mode]


def check_visible_launch(host):
    launch, window = host.mutations()
    assert Path(launch[0]).name == 'open', launch
    flags = launch[launch.index('--args') + 1:]
    opts = ''.join(arg.removeprefix('-') for arg in launch[1:launch.index('--args')] if arg.startswith('-'))
    assert 'g' in opts and 'n' not in opts and str(host.app) in launch
    assert host.profile in flags and PORT in flags and '--no-startup-window' in flags
    assert not any(flag.startswith('--headless') for flag in flags)
    assert window[0] == 'cdp_window'


def check_loop(host):
    host.receipt.unlink(missing_ok=True)
    host.reset()
    host.fail_next_ps = True
    child = os.fork()
    if child == 0:
        try:
            launcher._BUNDLE.clear()
            os.environ['CHROME_AUTOMATION_WATCH_INTERVAL'] = '0.1'
            code = launcher.main(('watch',), 'chrome-automation')
        except BaseException:
            code = 123
        os._exit(code)
    reaped = False
    try:
        deadline = time.monotonic() + 8
        while not host.receipt.exists() and time.monotonic() < deadline:
            found, status = os.waitpid(child, os.WNOHANG)
            if found:
                reaped = True
                raise AssertionError(f'watch stopped after one failed pass (wait status {status})')
            time.sleep(0.02)
        assert host.receipt.exists(), 'watch did not recover from the failed pass'
        real_kill(child, signal.SIGTERM)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            found, status = os.waitpid(child, os.WNOHANG)
            if found:
                reaped = True
                assert os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, status
                return
            time.sleep(0.02)
        raise AssertionError('watch did not exit after SIGTERM')
    finally:
        if not reaped:
            with contextlib.suppress(ProcessLookupError):
                real_kill(child, signal.SIGKILL)
            os.waitpid(child, 0)


with tempfile.TemporaryDirectory(prefix='watch-launcher-') as tmp:
    host = Host(Path(tmp))
    env = dict(HOME=str(host.home), AE_SESSION='', CLAUDECODE='', CHROME_AUTOMATION_APP=str(host.app),
               CHROME_AUTOMATION_MODE='', CHROME_AUTOMATION_TIMEOUT='0.5')
    with patch.dict(os.environ, env), patch.object(launcher, 'run', host.run), \
         patch.object(launcher, 'kernel_record', host.kernel_record), patch.object(launcher.os, 'kill', host.kill), \
         patch.object(launcher, 'create_background_window', host.cdp_window):
        host.command('ensure')
        check_visible_launch(host)

        for headless in (False, True):
            host.reset(processes={WATCH_PID: host.owned(headless)}, listener=WATCH_PID)
            host.command('ensure')
            assert not host.mutations(), host.calls

        host.reset(processes={OTHER_PID: ['/other/Chrome.app/Contents/MacOS/Chrome', host.profile]})
        host.command('ensure', rc=1)
        assert not host.mutations(), host.calls
        host.reset(listener=OTHER_PID)
        host.command('ensure', rc=1)
        assert not host.mutations(), host.calls
        host.reset(processes={OTHER_PID: [host.beta]})
        message = host.command('ensure', rc=1)
        assert ('quit' in message.lower() or any('quit' in ' '.join(call).lower()
                for call in host.calls if Path(call[0]).name == 'osascript')), message
        assert not host.mutations(), host.calls
        host.reset()
        host.native_click_during_open = True
        host.command('ensure', rc=1)
        assert host.processes == {OTHER_PID: [host.beta]}
        assert not [call for call in host.mutations() if call[0] != 'open'], host.calls
        host.reset()
        host.command('ensure')
        check_visible_launch(host)

        host.reset(processes={WATCH_PID: host.owned()}, listener=WATCH_PID)
        host.command('stop')
        assert host.pause.exists(), 'stop must persist the pause'
        assert 'paused' in host.command('status').lower()
        host.reset()
        host.command('ensure')
        assert not host.mutations(), host.calls
        for word in ('start', 'visible', 'headless', 'dock', 'signin'):
            host.reset()
            host.pause.touch()
            host.command(word)
            assert not host.pause.exists(), f'{word} did not clear the pause'
        host.reset()
        for word in ('ensure', 'watch'):
            for variable in ('AE_SESSION', 'CLAUDECODE'):
                host.command(word, rc=1, **{variable: 'fixture-seat'})
            host.command(word, rc=2, program='chrome-headless')
        assert not host.mutations(), host.calls
        check_loop(host)
print('PASS: Chrome watch ensure, pause, recovery and termination')
PY
