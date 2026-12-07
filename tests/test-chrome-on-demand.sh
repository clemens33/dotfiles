#!/bin/sh
# Offline acceptance of both installed Claude Chrome MCP routes. Only the browser
# launcher and the pinned MCP peer are faked; the configured route is real.
set -eu
ROOT=${1:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
if ! command -v node >/dev/null 2>&1; then
    printf '%s\n' 'SKIP: Chrome on-demand acceptance needs Node on PATH (0 cases ran)'
    exit 0
fi
python3 - "$ROOT" <<'PY'
import json
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1]).resolve()
servers = json.loads((root / 'claude/browser-mcp.json').read_text())['mcpServers']

LAUNCHER = r'''
import json, os, sys, time
from pathlib import Path
home = Path(os.environ['HOME'])
port = '9223' if Path(sys.argv[0]).name == 'chrome-headless' else '9222'
with (home / 'launcher-events').open('a') as log:
    log.write(json.dumps([port, *sys.argv[1:]]) + '\n')
if (home / f'{port}.foreign').exists():
    sys.exit(f'port {port} is in use by another process (pid 831); nothing changed.')
ready = home / f'{port}.ready'
if not ready.exists():
    time.sleep(0.1)  # Simulate the launcher waiting for its own port.
    ready.touch()
'''

PEER = r'''
import json, os, sys
from pathlib import Path
home = Path(os.environ['HOME'])
port = next(arg.rsplit(':', 1)[1] for arg in sys.argv[1:] if arg.startswith('--browser-url='))
for line in sys.stdin.buffer:
    message = json.loads(line)
    method = message['method']
    if 'id' not in message:
        continue
    if method == 'initialize':
        result = {'protocolVersion': message['params']['protocolVersion'],
                  'capabilities': {'tools': {}},
                  'serverInfo': {'name': 'chrome_devtools', 'version': '1.8.0'}}
    elif method == 'tools/list':
        result = {'tools': []}
    else:
        assert method == 'tools/call', message
        ready = (home / f'{port}.ready').exists()
        with (home / f'{port}.forwarded').open('a') as log:
            log.write(json.dumps({'ready': ready, **message}) + '\n')
        result = {'content': [{'type': 'text', 'text': 'page received' if ready else 'browser offline'}],
                  'isError': not ready}
    print(json.dumps({'jsonrpc': '2.0', 'id': message['id'], 'result': result}), flush=True)
'''


def executable(path, body):
    path.write_text(f'#!{sys.executable}\n{body}')
    path.chmod(0o700)


def events(path):
    return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []


def exercise(home, name, port, paths):
    config = servers[name]
    command = [config['command'], *config['args']]
    env = dict(os.environ, **config.get('env', {}))
    env.update(HOME=str(home), PATH=f"{paths}{os.pathsep}{os.environ['PATH']}",
               AE_SESSION='offline-chrome-mcp', CLAUDECODE='1', CHROME_AUTOMATION_TIMEOUT='0.5')
    for key in ('NODE_OPTIONS', 'PYTHONPATH'):
        env.pop(key, None)
    launch_log = home / 'launcher-events'
    ready = home / f'{port}.ready'
    foreign = home / f'{port}.foreign'
    forwarded = home / f'{port}.forwarded'
    begin_launches = len(events(launch_log))
    next_id = 0
    pending = b''
    with (home / f'{port}.stderr').open('w+') as stderr, selectors.DefaultSelector() as selector:
        peer = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=stderr, env=env)
        selector.register(peer.stdout, selectors.EVENT_READ)

        def request(method, params=None, *, notification=False):
            nonlocal next_id, pending
            next_id += 1
            message = {'jsonrpc': '2.0', 'method': method}
            if not notification:
                message['id'] = next_id
            if params is not None:
                message['params'] = params
            peer.stdin.write(json.dumps(message).encode() + b'\n')
            peer.stdin.flush()
            if notification:
                return None
            deadline = time.monotonic() + 6
            while b'\n' not in pending:
                assert selector.select(max(0, deadline - time.monotonic())), f'{name}: no reply to {message}'
                chunk = os.read(peer.stdout.fileno(), 4096)
                assert chunk, f'{name}: EOF replying to {message}'
                pending += chunk
            line, pending = pending.split(b'\n', 1)
            response = json.loads(line)
            assert response.get('id') == next_id, response
            assert 'result' in response, response
            return response['result']

        def call(tool, **arguments):
            return request('tools/call', {'name': tool, 'arguments': arguments})

        try:
            initialized = request('initialize', {'protocolVersion': '2025-03-26', 'capabilities': {},
                                  'clientInfo': {'name': 'on-demand-offline', 'version': '1'}})
            assert initialized['protocolVersion'] == '2025-03-26', initialized
            request('notifications/initialized', notification=True)
            assert request('tools/list') == {'tools': []}
            assert len(events(launch_log)) == begin_launches and not ready.exists(), f'{name}: idle launch'
            if port == '9222':
                denied = call('new_page', url='https://example.invalid/', isolatedContext='isolated')
                assert denied.get('isError') is True, denied
                assert len(events(launch_log)) == begin_launches, f'{name}: rejected call launched browser'

            opened = call('new_page', url='https://example.invalid/', background=False)
            assert opened == {'content': [{'type': 'text', 'text': 'page received'}], 'isError': False}, (
                f'{name}: first tool call reached the MCP peer before {port} was ready: {opened}')
            first = events(forwarded)
            assert len(first) == 1 and first[0]['ready'], first
            assert first[0]['params']['arguments']['background'] is (port == '9222'), first
            assert events(launch_log)[begin_launches:] == [[port, 'ensure']], events(launch_log)

            ready.unlink()  # Model the owner quitting Beta or Dev stopping between calls.
            assert request('tools/list') == {'tools': []}
            assert not ready.exists(), f'{name}: browser restarted with no tool call'
            foreign.touch()
            refused = call('list_pages')
            text = ' '.join(item.get('text', '') for item in refused.get('content', []))
            assert refused.get('isError') is True and port in text and '831' in text, refused
            assert events(forwarded) == first, f'{name}: forwarded a call to a foreign port owner'
            assert not ready.exists(), f'{name}: opened beside a foreign port owner'
            foreign.unlink()
            assert call('list_pages').get('isError') is False, f'{name}: recovery after refusal'
            assert len(events(forwarded)) == 2 and events(forwarded)[-1]['ready'], events(forwarded)
            peer.stdin.close()
            assert peer.wait(timeout=6) == 0, f'{name}: failed to exit after EOF'
        except BaseException:
            stderr.seek(0)
            if details := stderr.read():
                print(details, file=sys.stderr, end='')
            raise
        finally:
            if peer.poll() is None:
                peer.terminate()
                try:
                    peer.wait(timeout=6)
                except subprocess.TimeoutExpired:
                    peer.kill()
                    peer.wait(timeout=6)


with tempfile.TemporaryDirectory(prefix='chrome-on-demand-') as scratch:
    home = Path(scratch)
    bin_dir = home / '.local/bin'
    bin_dir.mkdir(parents=True)
    for entry in (root / 'bin').iterdir():
        if entry.name not in {'chrome-automation', 'chrome-headless', 'npx'}:
            (bin_dir / entry.name).symlink_to(entry.resolve())
    executable(bin_dir / 'chrome-automation', LAUNCHER)
    executable(bin_dir / 'chrome-headless', LAUNCHER)
    executable(bin_dir / 'npx', PEER)
    failures = []
    for name, port in [('chrome-devtools', '9222'), ('chrome-devtools-headless', '9223')]:
        try:
            exercise(home, name, port, bin_dir)
        except (AssertionError, KeyError) as error:
            failures.append(str(error))
        else:
            print(f'PASS: {name} launches only on a tool call, waits for {port}, and recovers after a refusal')
    if failures:
        sys.exit('\n'.join(f'FAIL: {failure}' for failure in failures))
PY
