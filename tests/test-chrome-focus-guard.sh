#!/bin/sh
# Offline acceptance of the Claude MCP wire route. A fake npx records the
# requests reaching the pinned server. No browser starts and no port opens.
set -eu

ROOT=${1:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
if ! command -v node >/dev/null 2>&1; then
    if [ "${CHROME_FOCUS_GUARD_REQUIRE_NODE:-0}" = 1 ]; then
        printf '%s\n' 'FAIL: focus guard acceptance requires Node on PATH' >&2
        exit 1
    fi
    printf '%s\n' 'SKIP: focus guard acceptance needs Node on PATH (0 cases ran)'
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

root = Path(sys.argv[1])
servers = json.loads((root / 'claude/browser-mcp.json').read_text())['mcpServers']
stub = rf'''#!{sys.executable}
import json, os, sys
from pathlib import Path
home = Path(os.environ['HOME'])
(home / 'npx-argv').write_text(json.dumps(sys.argv[1:]))
for line in sys.stdin.buffer:
    message = json.loads(line)
    with (home / 'mcp-requests').open('ab') as log:
        log.write(line)
    if isinstance(message, dict) and 'id' in message:
        if message['method'] == 'initialize':
            result = {{'protocolVersion': message['params']['protocolVersion'],
                       'serverInfo': {{'name': 'chrome_devtools', 'version': '1.8.0'}},
                       'capabilities': {{'tools': {{}}}}}}
        else:
            result = {{'content': [{{'type': 'text', 'text': 'fake MCP reply'}}]}}
        answer = json.dumps({{'jsonrpc': '2.0', 'id': message['id'], 'result': result}})
        sys.stdout.buffer.write(b'  ' + answer.encode() + b' \r\n')
        sys.stdout.buffer.flush()
'''

initialize = {'jsonrpc': '2.0', 'id': 0, 'method': 'initialize',
              'params': {'protocolVersion': '2025-03-26', 'capabilities': {},
                         'clientInfo': {'name': 'offline-fixture', 'version': '1.0.0'}}}
initialized = {'jsonrpc': '2.0', 'method': 'notifications/initialized'}

def tool(call_id, name, args):
    return {'jsonrpc': '2.0', 'id': call_id, 'method': 'tools/call',
            'params': {'name': name, 'arguments': args}}

failures = []

def check(condition, message):
    if not condition:
        failures.append(message)

def wire(message):
    return b'  ' + json.dumps(message).encode() + b' \r\n'


def receive(selector, stream, call_id):
    reply = bytearray()
    deadline = time.monotonic() + 5
    while not reply.endswith(b'\n'):
        left = deadline - time.monotonic()
        if left <= 0 or not selector.select(timeout=left):
            raise TimeoutError(f'no complete reply to {call_id}')
        chunk = os.read(stream.fileno(), 4096)
        if not chunk:
            raise EOFError(f'no reply to {call_id}')
        reply.extend(chunk)
    return bytes(reply)


with tempfile.TemporaryDirectory(prefix='chrome-mcp-') as scratch:
    home = Path(scratch)
    local_bin = home / '.local/bin'
    local_bin.mkdir(parents=True)
    for entry in (root / 'bin').iterdir():
        if entry.name not in ('chrome-automation', 'chrome-headless'):
            (local_bin / entry.name).symlink_to(entry.resolve())
    # The guard starts the browser on demand; here both launchers report it as running.
    for launcher in ('chrome-automation', 'chrome-headless'):
        (local_bin / launcher).write_text('#!/bin/sh\nexit 0\n')
        (local_bin / launcher).chmod(0o700)
    npx = local_bin / 'npx'
    npx.write_text(stub)
    npx.chmod(0o700)
    env = dict(os.environ, HOME=scratch, PATH=f"{local_bin}{os.pathsep}{os.environ['PATH']}")
    for name in ('NODE_OPTIONS', 'PYTHONPATH'):
        env.pop(name, None)

    def test_server(name, port, requests, batch=None):
        config = servers.get(name)
        if not config:
            failures.append(f'Claude opt-in config has no {name}')
            return [], [], [], []
        command = [config['command'], *config['args']]
        child_env = dict(env, **config.get('env', {}))
        (home / 'mcp-requests').write_text('')
        (home / 'npx-argv').write_text('[]')
        answers = []
        raw_answers = []
        with (home / 'stderr').open('w+') as stderr:
            try:
                with subprocess.Popen(command, env=child_env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=stderr) as server:
                    try:
                        with selectors.DefaultSelector() as selector:
                            selector.register(server.stdout, selectors.EVENT_READ)
                            for message in [initialize, initialized, *requests]:
                                server.stdin.write(wire(message))
                                server.stdin.flush()
                                if 'id' not in message:
                                    continue
                                raw = receive(selector, server.stdout, message['id'])
                                raw_answers.append(raw)
                                answers.append(json.loads(raw))
                        if batch is not None:
                            server.stdin.write(wire(batch))
                            server.stdin.flush()
                            check(server.wait(timeout=5) != 0, f'{name} did not reject a guarded batch')
                        server.stdin.close()
                        if batch is None:
                            check(server.wait(timeout=5) == 0, f'{name} failed to stop after EOF')
                    finally:
                        if server.poll() is None:
                            server.kill()
                            server.wait(timeout=5)
            except (OSError, ValueError, EOFError, subprocess.TimeoutExpired) as error:
                stderr.seek(0)
                failures.append(f'{name}: {error}: {stderr.read()}')
        child_argv = json.loads((home / 'npx-argv').read_text())
        check([arg for arg in child_argv if arg.startswith('--browser-url=')]
              == [f'--browser-url=http://127.0.0.1:{port}'],
              f'{name} does not pass exactly one loopback browser URL for port {port}: {child_argv}')
        check(all(flag in child_argv for flag in ('--no-usage-statistics', '--no-performance-crux')),
              f'{name} lost the privacy flags: {child_argv}')
        raw_events = (home / 'mcp-requests').read_bytes().splitlines(keepends=True)
        events = [json.loads(line) for line in raw_events]
        check(events[:2] == [initialize, initialized] and answers and answers[0].get('id') == 0,
              f'{name} did not preserve the MCP handshake: {events[:2]}, {answers[:1]}')
        return events[2:], answers[1:], raw_events[2:], raw_answers[1:]

    url = 'https://example.invalid/'
    missing = tool(1, 'new_page', {'url': url, 'timeout': 12000})
    false = tool('focus-2', 'new_page', {'url': url, 'background': False})
    non_boolean = tool('focus-bad', 'new_page', {'url': url, 'background': 'false'})
    selection = tool(3, 'select_page', {'pageId': 4, 'bringToFront': True})
    isolated = tool(4, 'new_page', {'url': url, 'isolatedContext': 'scratch', 'background': True})
    invalid = tool('bad-args', 'new_page', [url])
    notification = {key: value for key, value in false.items() if key != 'id'}
    isolated_notification = {key: value for key, value in isolated.items() if key != 'id'}
    unchanged = {'jsonrpc': '2.0', 'id': 5, 'method': 'tools/list'}
    requests = [missing, false, non_boolean, selection, isolated, invalid, notification, isolated_notification, unchanged]
    events, answers, raw_events, raw_answers = test_server('chrome-devtools', 9222, requests)
    expected = [
        tool(1, 'new_page', {'url': url, 'timeout': 12000, 'background': True}),
        tool('focus-2', 'new_page', {'url': url, 'background': True}),
        tool('focus-bad', 'new_page', {'url': url, 'background': True}),
        tool(3, 'select_page', {'pageId': 4}),
        {'jsonrpc': '2.0', 'method': 'tools/call',
         'params': {'name': 'new_page', 'arguments': {'url': url, 'background': True}}},
        unchanged,
    ]
    check(events == expected, f'signed-in MCP forwarded unexpected calls; child received {events}')
    check([reply.get('id') for reply in answers] == [request['id'] for request in requests if 'id' in request],
          f'signed-in MCP did not preserve the reply IDs: {answers}')
    for reply in answers:
        if reply.get('id') in (4, 'bad-args'):
            check(reply.get('result', {}).get('isError') is True, f'unsafe request has no local tool error: {reply}')
        else:
            check(reply.get('result', {}).get('content') == [{'type': 'text', 'text': 'fake MCP reply'}],
                  f'ordinary call did not preserve its server reply: {reply}')
    check(bool(raw_events) and raw_events[-1] == wire(unchanged),
          'ordinary client frame was not forwarded byte-identically')
    expected_reply = {'jsonrpc': '2.0', 'id': 5, 'result': {'content': [{'type': 'text', 'text': 'fake MCP reply'}]}}
    check(bool(raw_answers) and raw_answers[-1] == wire(expected_reply),
          'ordinary server frame was not forwarded byte-identically')

    events, _, _, _ = test_server('chrome-devtools', 9222, [], batch=[false])
    check(events == [], f'guarded batch reached the server: {events}')

    events, answers, _, _ = test_server('chrome-devtools-headless', 9223, [isolated])
    check(events == [isolated] and len(answers) == 1 and answers[0].get('id') == isolated['id'],
          f'headless MCP changed an isolatedContext request: {events}, {answers}')

if failures:
    sys.exit('FAIL:\n' + '\n'.join(failures))
print('PASS: confirmed MCP routing, background tabs, focus suppression and isolatedContext refusal')
PY
