#!/bin/sh
# Guards of the watch browser's launcher around a Chrome Beta that runs on its default profile (a
# Dock click on the app while the watch browser was down) and around a foreign owner of port 9222.
# Offline: ps, open, lsof and the kernel record are fixtures; nothing is launched or signalled.
#
# Requirement: no signed-in start, mode change, dock or sign-in opens or stops anything while such a
# Chrome Beta runs (the owner quits it); `chrome-debug stop` still works; `ensure` does not report
# success when a foreign process owns the port beside our running instance and does not restart it;
# `ensure` stays quiet about a stray while our instance already runs.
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
import subprocess
import sys
import tempfile
from unittest.mock import patch

source = importlib.machinery.SourceFileLoader('guards_launcher', sys.argv[1])
spec = importlib.util.spec_from_loader(source.name, source)
launcher = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
source.exec_module(launcher)
OURS, STRAY, FOREIGN = 410001, 410002, 410003
PORT = '--remote-debugging-port=9222'


def check(condition, message):
    if not condition:
        raise AssertionError(message)


class Host:
    def __init__(self, base):
        self.home = base / 'home'
        self.app = self.home / 'Applications/Google Chrome Beta.app'
        (self.app / 'Contents').mkdir(parents=True)
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(
            {'CFBundleIdentifier': 'com.google.Chrome.beta', 'CFBundleExecutable': 'Google Chrome Beta'}))
        self.beta = str(self.app / 'Contents/MacOS/Google Chrome Beta')
        self.profile = f'--user-data-dir={self.home / ".chrome-automation"}'
        self.reset()

    def reset(self, processes=None, listener=None):
        self.processes, self.listener, self.calls = dict(processes or {}), listener, []

    def run(self, *args):
        self.calls.append(args)
        name = Path(args[0]).name
        if name == 'uname':
            return subprocess.CompletedProcess(args, 0, 'Darwin\n', '')
        if name == 'ps':
            rows = ''.join(f'{pid} {" ".join(argv)}\n' for pid, argv in self.processes.items())
            return subprocess.CompletedProcess(args, 0, rows, '')
        if name == 'lsof':
            return subprocess.CompletedProcess(args, 0 if self.listener else 1, f'{self.listener}\n' if self.listener else '', '')
        if name == 'curl':
            return subprocess.CompletedProcess(args, 0, '{"webSocketDebuggerUrl":"ws://127.0.0.1:9222/devtools/browser/x"}', '')
        if name == 'open':
            return subprocess.CompletedProcess(args, 0, '', '')
        raise AssertionError(f'unexpected external call {args}')

    def kernel_record(self, pid):
        record = self.processes.get(pid)
        return (record[0], record) if record else None

    def kill(self, pid, signum):
        self.calls.append(('signal', pid, signum))
        self.processes.pop(pid, None)
        if self.listener == pid:
            self.listener = None

    def mutations(self):
        return [call for call in self.calls if Path(call[0]).name in ('open', 'signal')]

    def command(self, *words, rc=0, **env):
        out, err = io.StringIO(), io.StringIO()
        launcher._BUNDLE.clear()
        with patch.dict(os.environ, env), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            actual = launcher.main(words, 'chrome-automation')
        text = out.getvalue() + err.getvalue()
        check(actual == rc, f'{words}: expected exit {rc}, got {actual}: {text}')
        return text


with tempfile.TemporaryDirectory(prefix='watch-guards-') as tmp:
    host = Host(Path(tmp))
    visible = [host.beta, host.profile, PORT, '--no-startup-window']
    headless = [host.beta, host.profile, PORT, '--headless=new']
    stray = {STRAY: [host.beta]}
    env = dict(HOME=str(host.home), AE_SESSION='', CLAUDECODE='', CHROME_AUTOMATION_APP=str(host.app),
               CHROME_AUTOMATION_MODE='', CHROME_AUTOMATION_TIMEOUT='0.5')
    with patch.dict(os.environ, env), patch.object(launcher, 'run', host.run), \
         patch.object(launcher, 'kernel_record', host.kernel_record), patch.object(launcher.os, 'kill', host.kill), \
         patch.object(launcher, 'create_background_window', lambda path: None):
        # Nothing of ours runs, a stray does: every launching word refuses, nothing is opened.
        for word in ('start', 'visible', 'headless', 'dock', 'signin'):
            host.reset(stray)
            text = host.command(word, rc=1)
            check('Cmd+Q' in text and str(STRAY) in text, f'{word}: the refusal must name the stray and the step: {text}')
            check(not host.mutations(), f'{word} opened or signalled beside the stray: {host.calls}')
        # Ours runs, a stray too: a mode change stops nothing and starts nothing.
        for word, mine in (('visible', visible), ('headless', visible), ('dock', headless), ('signin', visible)):
            host.reset({OURS: mine, **stray}, listener=OURS)
            host.command(word, rc=1)
            check(not host.mutations(), f'{word} changed our instance beside the stray: {host.calls}')
        # A plain `start` with ours running is only a report, with or without a stray.
        host.reset({OURS: visible, **stray}, listener=OURS)
        host.command('start')
        check(not host.mutations(), host.calls)
        # stop still works with a stray around and signals only our process.
        host.reset({OURS: visible, **stray}, listener=OURS)
        host.command('stop')
        check([call for call in host.calls if call[0] == 'signal'] == [('signal', OURS, 15)], host.calls)
        (host.home / '.local/state/chrome-automation/paused').unlink()  # `stop` paused the on-demand start

        # ensure: ours runs and a stray too: nothing to start, nothing to report.
        host.reset({OURS: visible, **stray}, listener=OURS)
        host.command('ensure')
        check(not host.mutations(), host.calls)
        # ensure: a foreign process owns the port beside our running instance: refused, no restart.
        for mine in (visible, headless):
            host.reset({OURS: mine}, listener=FOREIGN)
            text = host.command('ensure', rc=1)
            check(str(FOREIGN) in text and not host.mutations(), f'{text} {host.calls}')
print('PASS: watch launcher guards refuse beside a stray and a foreign port owner')
PY
