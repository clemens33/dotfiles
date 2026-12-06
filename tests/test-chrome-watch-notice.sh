#!/bin/sh
# `chrome-automation watch` reports a stray Chrome Beta once, skips quietly while another operation
# holds the lock, and acts again once both are over. Offline: ps, open, osascript and the kernel
# record are fixtures; the loop runs in a forked child and ends on SIGTERM.
#
# Requirement: a Chrome Beta on its default profile (a Dock click while the watch browser was
# down) is named in one notification, not one per pass; the keep-alive neither starts beside it
# nor signals it; a busy lock (sign-in, a command of the owner) is no error; the browser starts as
# soon as the stray is gone.
set -eu
ROOT=${CHROME_FOCUS_ROOT:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT/bin/chrome-automation" <<'PY'
import fcntl
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import time
from unittest.mock import patch

source = importlib.machinery.SourceFileLoader('notice_launcher', sys.argv[1])
spec = importlib.util.spec_from_loader(source.name, source)
launcher = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
source.exec_module(launcher)
real_kill = os.kill
PORT = '--remote-debugging-port=9222'


def check(condition, message):
    if not condition:
        raise AssertionError(message)


with tempfile.TemporaryDirectory(prefix='watch-notice-') as tmp:
    base = Path(tmp)
    home = base / 'home'
    app = home / 'Applications/Google Chrome Beta.app'
    (app / 'Contents').mkdir(parents=True)
    (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(
        {'CFBundleIdentifier': 'com.google.Chrome.beta', 'CFBundleExecutable': 'Google Chrome Beta'}))
    beta = str(app / 'Contents/MacOS/Google Chrome Beta')
    profile = f'--user-data-dir={home / ".chrome-automation"}'
    stray_file, notices, opens, passes = (base / name for name in ('stray', 'notices', 'opens', 'passes'))
    ours = base / 'ours'
    stray_file.touch()

    def run(*args):
        name = Path(args[0]).name
        if name == 'uname':
            return subprocess.CompletedProcess(args, 0, 'Darwin\n', '')
        if name == 'ps':
            with passes.open('a') as log:
                log.write('x\n')
            rows = []
            if stray_file.exists():
                rows.append(f'410002 {beta}')
            if ours.exists():
                rows.append(f'410001 {beta} {profile} {PORT} --no-startup-window')
            return subprocess.CompletedProcess(args, 0, '\n'.join(rows) + '\n', '')
        if name == 'lsof':
            return subprocess.CompletedProcess(args, 0 if ours.exists() else 1, '410001\n' if ours.exists() else '', '')
        if name == 'curl':
            return subprocess.CompletedProcess(
                args, 0, '{"webSocketDebuggerUrl":"ws://127.0.0.1:9222/devtools/browser/fixture"}', '')
        if name == 'osascript':
            with notices.open('a') as log:
                log.write(' '.join(args) + '\n')
            return subprocess.CompletedProcess(args, 0, '', '')
        if name == 'open':
            flags = args[args.index('--args') + 1:]
            ours.write_text(' '.join(flags))
            with opens.open('a') as log:
                log.write(json.dumps(args) + '\n')
            return subprocess.CompletedProcess(args, 0, '', '')
        raise AssertionError(f'unexpected external call {args}')

    def kernel_record(pid):
        if pid == 410001 and ours.exists():
            argv = [beta, profile, PORT, '--no-startup-window', *ours.read_text().split()[3:]]
            return beta, argv
        return None

    def kill(pid, signum):
        raise AssertionError(f'watch signalled {pid}')

    def lines(path):
        return path.read_text().splitlines() if path.exists() else []

    def wait(condition, what):
        deadline = time.monotonic() + 8
        while not condition():
            check(time.monotonic() < deadline, f'timed out waiting for {what}: passes={len(lines(passes))} '
                  f'notices={lines(notices)} opens={lines(opens)}')
            time.sleep(0.02)

    env = dict(HOME=str(home), AE_SESSION='', CLAUDECODE='', CHROME_AUTOMATION_APP=str(app),
               CHROME_AUTOMATION_TIMEOUT='0.5', CHROME_AUTOMATION_WATCH_INTERVAL='0.05')
    lock = home / '.local/state/chrome-automation/lock'
    lock.parent.mkdir(parents=True)
    with patch.dict(os.environ, env), patch.object(launcher, 'run', run), \
         patch.object(launcher, 'kernel_record', kernel_record), patch.object(launcher.os, 'kill', kill), \
         patch.object(launcher, 'create_background_window', lambda path: None):
        child = os.fork()
        if child == 0:
            try:
                code = launcher.main(('watch',), 'chrome-automation')
            except BaseException:
                code = 123
            os._exit(code)
        try:
            # The stray is on screen: several passes, one notification, nothing started.
            wait(lambda: len(lines(passes)) >= 6, 'several watch passes')
            check(len(lines(notices)) == 1, f'one notification expected: {lines(notices)}')
            check('Quit' in lines(notices)[0] or 'quit' in lines(notices)[0], lines(notices)[0])
            check(not lines(opens), 'watch started a browser beside the stray')

            # A busy lock is no error and no notification, even with the stray gone.
            handle = open(lock, 'a+')
            fcntl.flock(handle, fcntl.LOCK_EX)
            stray_file.unlink()
            seen = len(lines(passes))
            time.sleep(0.4)
            check(len(lines(passes)) == seen, 'a pass ran while another operation held the lock')
            check(len(lines(notices)) == 1 and not lines(opens), 'the busy lock caused a notice or a start')
            fcntl.flock(handle, fcntl.LOCK_UN)
            handle.close()

            # Lock free and the stray gone: one start, in the background (-ga, no -n).
            wait(lambda: len(lines(opens)) == 1, 'the start after the stray left')
            opened = json.loads(lines(opens)[0])
            check(opened[1] == '-ga' and profile in opened and PORT in opened, opened)
            time.sleep(0.3)
            check(len(lines(opens)) == 1 and len(lines(notices)) == 1, 'later passes started or notified again')
            real_kill(child, signal.SIGTERM)
            _, status = os.waitpid(child, 0)
            child = 0
            check(os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0, f'watch exit status {status}')
        finally:
            if child:
                real_kill(child, signal.SIGKILL)
                os.waitpid(child, 0)
print('PASS: watch notifies a stray once, skips a busy lock and starts when the way is free')
PY
