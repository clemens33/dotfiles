#!/bin/sh
# Offline lifecycle cases of the on-demand start in ae-browser-watch-guard, through the configured
# Claude route. The launcher and the pinned MCP peer are fakes; no browser starts, no port opens.
#
# Requirement: a start is bounded and answered by one tool error; a closed connection or SIGTERM
# during a start ends it and the call is never sent; nothing of an ended start stays behind, also
# not a helper that ignores SIGINT; frames sent during a start keep their order.
set -eu
ROOT=${1:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
if ! command -v node >/dev/null 2>&1; then
    printf '%s\n' 'SKIP: Chrome on-demand lifecycle needs Node on PATH (0 cases ran)'
    exit 0
fi
python3 - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1]).resolve()
config = json.loads((root / 'claude/browser-mcp.json').read_text())['mcpServers']['chrome-devtools']
# The guard's bound is 5 x CHROME_AUTOMATION_TIMEOUT + 5 s, then SIGINT, 3 s grace, SIGKILL.
TIMEOUT = '0.2'
BOUND = 5 * float(TIMEOUT) + 5
GRACE = 3

# A helper that ignores SIGINT, keeps the launcher's stderr open and records itself once it does.
HELPER = r'''
import os, signal, sys, time
from pathlib import Path
signal.signal(signal.SIGINT, signal.SIG_IGN)
Path(sys.argv[1]).write_text(str(os.getpid()))
time.sleep(60)
'''

LAUNCHER = r'''
import os, signal, subprocess, sys, time
from pathlib import Path
home = Path(os.environ['HOME'])
mode = (home / 'mode').read_text()
if mode == 'ready':
    sys.exit(0)
if mode == 'slow':
    (home / 'launcher.pid').write_text(str(os.getpid()))
    time.sleep(1)
    sys.exit(0)
if mode == 'hang':          # ignores the polite end
    signal.signal(signal.SIGINT, signal.SIG_IGN)
elif mode == 'yield':       # ends at once on SIGINT and calls that success
    signal.signal(signal.SIGINT, lambda *_: os._exit(0))
subprocess.Popen([sys.executable, '-c', os.environ['HELPER'], str(home / 'helper.pid')])
while not (home / 'helper.pid').exists():
    time.sleep(0.01)
(home / 'launcher.pid').write_text(str(os.getpid()))
time.sleep(60)
'''

PEER = r'''
import json, os, sys
from pathlib import Path
home = Path(os.environ['HOME'])
for line in sys.stdin.buffer:
    message = json.loads(line)
    with (home / 'received').open('a') as log:
        log.write(json.dumps([message['method'], message.get('id'), message.get('params', {}).get('n')]) + '\n')
    if 'id' in message:
        print(json.dumps({'jsonrpc': '2.0', 'id': message['id'],
                          'result': {'content': [{'type': 'text', 'text': 'peer reply'}]}}), flush=True)
'''


def frame(method, call_id=None, **params):
    message = {'jsonrpc': '2.0', 'method': method}
    if call_id is not None:
        message['id'] = call_id
    if params:
        message['params'] = params
    return json.dumps(message).encode() + b'\n'


def call(call_id):
    return frame('tools/call', call_id, name='list_pages', arguments={})


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def gone(home, seconds=3):
    pids = [int((home / name).read_text()) for name in ('launcher.pid', 'helper.pid') if (home / name).exists()]
    deadline = time.monotonic() + seconds
    while any(map(alive, pids)) and time.monotonic() < deadline:
        time.sleep(0.02)
    return not any(map(alive, pids))


class Guard:
    def __init__(self, home, mode):
        self.home = home
        for name in ('launcher.pid', 'helper.pid', 'received'):
            (home / name).unlink(missing_ok=True)
        (home / 'mode').write_text(mode)
        bin_dir = home / '.local/bin'
        env = dict(os.environ, HOME=str(home), PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                   HELPER=HELPER, CHROME_AUTOMATION_TIMEOUT=TIMEOUT)
        env.pop('NODE_OPTIONS', None)
        self.process = subprocess.Popen([config['command'], *config['args']], env=env,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.pending = b''
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    def send(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def reply(self, seconds):
        deadline = time.monotonic() + seconds
        while b'\n' not in self.pending:
            assert self.selector.select(max(0, deadline - time.monotonic())), 'no reply in time'
            chunk = os.read(self.process.stdout.fileno(), 65536)
            assert chunk, 'the guard closed its output'
            self.pending += chunk
        line, self.pending = self.pending.split(b'\n', 1)
        return json.loads(line)

    def started(self):
        deadline = time.monotonic() + 5
        while not (self.home / 'launcher.pid').exists():
            assert time.monotonic() < deadline, 'the launcher did not start'
            time.sleep(0.01)

    def received(self):
        path = self.home / 'received'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
            self.process.wait(timeout=5)
        for name in ('launcher.pid', 'helper.pid'):
            if (self.home / name).exists():
                try:
                    os.kill(int((self.home / name).read_text()), signal.SIGKILL)
                except ProcessLookupError:
                    pass
        self.selector.close()


def timeout_case(guard):
    began = time.monotonic()
    guard.send(call(1))
    answer = guard.reply(BOUND + GRACE + 5)
    elapsed = time.monotonic() - began
    assert answer['id'] == 1 and answer['result'].get('isError') is True, answer
    assert '9222' in answer['result']['content'][0]['text'], answer
    assert 'did not finish' in answer['result']['content'][0]['text'], answer
    assert elapsed >= BOUND - 0.5, f'ended before its bound: {elapsed}'
    assert gone(guard.home), 'the launcher or its helper survived the timeout'
    assert not guard.received(), f'a call of an ended start was sent: {guard.received()}'
    # The connection stays usable, and the next request is a fresh try.
    (guard.home / 'mode').write_text('ready')
    guard.send(call(2))
    answer = guard.reply(5)
    assert answer['id'] == 2 and not answer['result'].get('isError'), answer
    assert guard.received() == [['tools/call', 2, None]], guard.received()


def eof_case(guard):
    guard.send(call(1))
    guard.started()
    # A frame already waiting behind the call must not hide the end of the connection.
    guard.send(frame('notifications/cancelled', requestId=1))
    time.sleep(0.2)
    guard.process.stdin.close()
    assert guard.process.wait(timeout=GRACE + 3) is not None
    assert gone(guard.home), 'the launcher or its helper survived the closed connection'
    assert not guard.received(), f'sent after the connection closed: {guard.received()}'
    assert guard.process.stdout.read() == b'', 'replied after the connection closed'


def signal_case(guard):
    guard.send(call(1))
    guard.started()
    guard.process.send_signal(signal.SIGTERM)
    assert guard.process.wait(timeout=GRACE + 3) == 143, guard.process.returncode
    assert gone(guard.home), 'the launcher or its helper survived SIGTERM'
    assert not guard.received(), guard.received()


def order_case(guard):
    guard.send(call(1))
    guard.started()
    guard.send(b''.join(frame('notifications/progress', n=n) for n in range(2000)) + frame('tools/list', 2))
    assert guard.reply(10)['id'] == 1
    assert guard.reply(10)['id'] == 2
    want = [['tools/call', 1, None], *(['notifications/progress', None, n] for n in range(2000)), ['tools/list', 2, None]]
    assert guard.received() == want, f'{len(guard.received())} frames, first {guard.received()[:3]}'


cases = [
    ('a launcher that ignores SIGINT is ended after the bound with one tool error', 'hang', timeout_case),
    ('a launcher that exits 0 when it is ended still counts as failed, its helper ends too', 'yield', timeout_case),
    ('a closed connection ends a hung start and nothing is sent', 'hang', eof_case),
    ('a closed connection leaves no helper of a launcher that ends at once', 'yield', eof_case),
    ('SIGTERM ends a hung start and the guard', 'hang', signal_case),
    ('frames sent during a start reach the server in order', 'slow', order_case),
]
failures = []
with tempfile.TemporaryDirectory(prefix='chrome-lifecycle-') as scratch:
    home = Path(scratch)
    bin_dir = home / '.local/bin'
    bin_dir.mkdir(parents=True)
    (bin_dir / 'ae-browser-watch-guard').symlink_to(root / 'bin/ae-browser-watch-guard')
    for name, body in (('chrome-automation', LAUNCHER), ('npx', PEER)):
        (bin_dir / name).write_text(f'#!{sys.executable}\n{body}')
        (bin_dir / name).chmod(0o700)
    for name, mode, case in cases:
        guard = Guard(home, mode)
        try:
            case(guard)
        except (AssertionError, subprocess.TimeoutExpired) as error:
            failures.append(f'FAIL: {name}: {error}')
        else:
            print(f'PASS: {name}')
        finally:
            guard.close()
if failures:
    sys.exit('\n'.join(failures))
PY
