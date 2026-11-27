// Frozen acceptance cases for the chrome-devtools recording guard.
//
// Author: rguard-rev (Anthropic). Oracle: .local/rguard/design.md (sha256
// 887da334...), the lead rulings in .local/briefs/brief-rguard-build.md, and the
// chrome-devtools-mcp@1.14.0 package source (modelled in fake-peer.mjs). Nothing
// here is derived from the guard under test.
//
// Call chain under test: the chrome-devtools entry of claude/browser-mcp-rec.json,
// spawned literally (command, args, env) under a throwaway HOME whose
// ~/.local/bin links ae-browser-rec and ae-browser-rec-guard.mjs to the repo.
// A fake `npx` first on PATH runs fake-peer.mjs. Nothing contacts a browser and
// nothing uses :9222.
//
// Usage: node acceptance.mjs <repo root>
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const FIXTURES = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(process.argv[2] ?? path.join(FIXTURES, '..', '..'));
const TEST_URL = 'http://127.0.0.1:59222';
const WANT_FLAGS = (launch) => [
  `--browser-url=${TEST_URL}`, '--no-usage-statistics', '--no-performance-crux', '--screencast-fps=4',
  `--filesystem-root=${launch}`, '--page-id-routing', '--experimental-structured-content',
  '--no-experimental-screencast',
];
const FALLBACK_NOTE = 'Note: the previously selected page was closed.';
const MIB = 1024 * 1024;
// Agreed frame bounds (README "Frame bounds"): the guard must carry frames up to
// these sizes and must never forward a frame above OVERSIZE.
const OVERSIZE = 64 * MIB;

const TMP = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'rec-guard-acc-')));
const FAKE_BIN = path.join(TMP, 'fakebin');
fs.mkdirSync(FAKE_BIN);
const q = s => `'${s.replaceAll("'", "'\\''")}'`;
fs.writeFileSync(path.join(FAKE_BIN, 'npx'), [
  '#!/bin/sh',
  'FAKE_UMASK=$(umask)',
  'export FAKE_UMASK',
  `exec ${q(process.execPath)} ${q(path.join(FIXTURES, 'fake-peer.mjs'))} "$@"`,
  '',
].join('\n'), { mode: 0o755 });

const live = new Set();

// --- small helpers ------------------------------------------------------------------
class Failure extends Error {}
function assert(cond, msg) {
  if (!cond) throw new Failure(msg);
}
function canon(v) {
  if (Array.isArray(v)) return v.map(canon);
  if (v && typeof v === 'object') {
    return Object.fromEntries(Object.keys(v).sort().map(k => [k, canon(v[k])]));
  }
  return v;
}
const same = (a, b) => JSON.stringify(canon(a)) === JSON.stringify(canon(b));
const short = v => {
  const s = JSON.stringify(v);
  return s && s.length > 300 ? s.slice(0, 300) + '...' : s;
};
function withoutStructured(result) {
  const copy = { ...result };
  delete copy.structuredContent;
  return copy;
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function waitFor(cond, ms, what) {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    if (cond()) return;
    await sleep(50);
  }
  throw new Failure(`timed out after ${ms} ms waiting for ${what}`);
}
function timeout(p, ms, what) {
  let t;
  return Promise.race([p, new Promise((_, rej) => {
    t = setTimeout(() => rej(new Failure(`timed out after ${ms} ms: ${what}`)), ms);
  })]).finally(() => clearTimeout(t));
}

function makeHome(name) {
  const home = path.join(TMP, `home-${name}`);
  const bin = path.join(home, '.local', 'bin');
  fs.mkdirSync(bin, { recursive: true });
  fs.symlinkSync(path.join(ROOT, 'bin', 'ae-browser-rec'), path.join(bin, 'ae-browser-rec'));
  fs.symlinkSync(path.join(ROOT, 'bin', 'ae-browser-rec-guard.mjs'), path.join(bin, 'ae-browser-rec-guard.mjs'));
  fs.mkdirSync(path.join(home, 'workspace'));
  return home;
}

const DROP_ENV = ['AE_HOME', 'AE_SESSION', 'AE_DIR', 'AE_ORIGIN', 'AE_MODE', 'TMUX', 'TMUX_PANE', 'TMPDIR',
  'CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY', 'PLUGIN_DATA', 'XDG_CONFIG_HOME', 'NODE_OPTIONS',
  'FAKE_INITIAL_PAGES', 'FAKE_VERSION', 'FAKE_NAME', 'FAKE_CHUNK', 'FAKE_COALESCE', 'FAKE_IMAGE_BYTES',
  'FAKE_SNAPSHOT_BYTES', 'FAKE_PROTOCOL', 'FAKE_WRITE_ROOT'];

const recDef = JSON.parse(fs.readFileSync(path.join(ROOT, 'claude', 'browser-mcp-rec.json'), 'utf8'))
  .mcpServers['chrome-devtools'];

let sessionCount = 0;
class Session {
  constructor({ home, env = {} } = {}) {
    this.home = home ?? HOME;
    this.fakeDir = path.join(TMP, `fake-${++sessionCount}`);
    fs.mkdirSync(this.fakeDir);
    // Every process under test runs in its own throwaway cwd inside TMP.
    this.cwd = path.join(TMP, `cwd-${sessionCount}`, 'nested');
    fs.mkdirSync(this.cwd, { recursive: true });
    const base = { ...process.env };
    for (const k of DROP_ENV) delete base[k];
    this.env = {
      ...base,
      PATH: `${FAKE_BIN}${path.delimiter}${process.env.PATH}`,
      HOME: this.home,
      AE_BROWSER_REC_TEST_URL: TEST_URL,
      FAKE_DIR: this.fakeDir,
      FAKE_WRITE_ROOT: TMP,
      ...(recDef.env ?? {}),
      ...env,
    };
    this.nextId = 1000;
    this.pending = new Map();
    this.notifications = [];
    this.serverRequests = [];
    this.violations = [];
    this.stderr = '';
    this.roots = [{ uri: pathToFileURL(path.join(this.home, 'workspace')).href, name: 'workspace' }];
    this.maxLine = 0;
    this.proc = spawn(recDef.command, recDef.args ?? [], { cwd: this.cwd, env: this.env, stdio: ['pipe', 'pipe', 'pipe'] });
    live.add(this);
    this.alive = true;
    this.exited = new Promise(resolve => {
      this.proc.on('exit', (code, signal) => {
        this.alive = false;
        this.exitInfo = { code, signal };
        for (const p of this.pending.values()) p.reject(new Failure('guard exited while a request was pending'));
        this.pending.clear();
        resolve(this.exitInfo);
      });
    });
    this.proc.stdin.on('error', () => {});
    this.proc.stderr.on('data', d => { this.stderr += d.toString('utf8'); });
    const decoder = new TextDecoder('utf-8', { fatal: true });
    let buf = Buffer.alloc(0);
    this.stdoutClosed = new Promise(resolve => this.proc.stdout.on('close', () => {
      if (buf.length) this.violations.push(`unterminated trailing stdout (${buf.length} bytes): ${short(buf.subarray(0, 200).toString('utf8'))}`);
      resolve();
    }));
    this.proc.stdout.on('data', chunk => {
      buf = Buffer.concat([buf, chunk]);
      let nl;
      while ((nl = buf.indexOf(0x0a)) !== -1) {
        const line = buf.subarray(0, nl);
        buf = buf.subarray(nl + 1);
        this.maxLine = Math.max(this.maxLine, line.length);
        let msg;
        try {
          msg = JSON.parse(decoder.decode(line));
        } catch {
          this.violations.push(`non-JSON stdout line: ${short(line.toString('utf8'))}`);
          continue;
        }
        this.onMessage(msg);
      }
    });
  }

  onMessage(msg) {
    if (!msg || typeof msg !== 'object' || Array.isArray(msg) || msg.jsonrpc !== '2.0') {
      this.violations.push(`not a JSON-RPC 2.0 object: ${short(msg)}`);
      return;
    }
    if (typeof msg.method === 'string' && 'id' in msg) {
      this.serverRequests.push(msg);
      if (msg.method === 'roots/list') {
        this.write({ jsonrpc: '2.0', id: msg.id, result: { roots: this.roots } });
      } else {
        this.write({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: 'Method not found' } });
      }
      return;
    }
    if (typeof msg.method === 'string') {
      this.notifications.push(msg);
      return;
    }
    const key = JSON.stringify(msg.id);
    const waiter = this.pending.get(key);
    if (waiter) {
      this.pending.delete(key);
      waiter.resolve(msg);
    } else {
      this.unmatched = (this.unmatched ?? []).concat([msg]);
    }
  }

  write(msg) {
    this.writeRaw(JSON.stringify(msg) + '\n');
  }
  writeRaw(data) {
    if (this.alive) this.proc.stdin.write(data);
  }
  request(method, params, { id, ms = 20000 } = {}) {
    const rid = id ?? this.nextId++;
    this.lastId = rid;
    const p = new Promise((resolve, reject) => this.pending.set(JSON.stringify(rid), { resolve, reject }));
    const msg = { jsonrpc: '2.0', id: rid, method };
    if (params !== undefined) msg.params = params;
    this.write(msg);
    return timeout(p, ms, `${method} ${short(params)}`);
  }
  call(name, args, extra = {}) {
    return this.request('tools/call', { name, arguments: args, ...extra });
  }
  // Sends a raw frame for request id `rid`; resolves to its reply, or null when
  // the guard drops it (no reply within ms) or ends the transport.
  tryRaw(rid, frame, ms = 3000) {
    const p = new Promise((resolve, reject) => this.pending.set(JSON.stringify(rid), { resolve, reject }));
    this.writeRaw(frame);
    return timeout(p, ms, 'tryRaw').catch(() => {
      this.pending.delete(JSON.stringify(rid));
      return null;
    });
  }
  async init({ protocolVersion = '2025-11-25', roots = true } = {}) {
    this.initParams = {
      protocolVersion,
      capabilities: roots ? { roots: { listChanged: true } } : {},
      clientInfo: { name: 'rec-guard-acceptance', version: '1.0.0' },
    };
    const r = await this.request('initialize', this.initParams, { id: 1 });
    assert(r.result, `initialize failed: ${short(r)}`);
    this.initResult = r.result;
    this.write({ jsonrpc: '2.0', method: 'notifications/initialized' });
    return r;
  }

  // The fake peer's own record, read from disk.
  peerStart() {
    const f = fs.readdirSync(this.fakeDir).filter(n => n.endsWith('.start.json'));
    assert(f.length === 1, `expected one fake peer start record, found ${f.length}`);
    return JSON.parse(fs.readFileSync(path.join(this.fakeDir, f[0]), 'utf8'));
  }
  peerLog() {
    const f = fs.readdirSync(this.fakeDir).filter(n => n.endsWith('.jsonl'));
    if (!f.length) return [];
    assert(f.length === 1, `expected one fake peer log, found ${f.length}`);
    return fs.readFileSync(path.join(this.fakeDir, f[0]), 'utf8').split('\n').filter(Boolean).map(l => JSON.parse(l));
  }
  mark() {
    return this.peerLog().length;
  }
  inboundSince(mark) {
    return this.peerLog().slice(mark).filter(e => e.dir === 'in').map(e => e.msg);
  }
  upstreamCalls(mark, names = ['screencast_start', 'screencast_stop']) {
    return this.inboundSince(mark).filter(m => m && m.method === 'tools/call' && names.includes(m.params?.name));
  }
  createdBy(requestId) {
    const ids = this.inboundSince(0).filter(m => m && m.method === 'tools/call' && m.params?.name === 'new_page');
    const events = this.peerLog().filter(e => e.event === 'created');
    // Map our request to the id the fake saw: the guard may renumber ids.
    const seen = ids.map(m => m.id);
    const ev = events.find(e => same(e.requestId, requestId)) ??
      (seen.length ? events.find(e => same(e.requestId, seen[seen.length - 1])) : undefined);
    assert(ev, `the fake created no page for request ${requestId}`);
    return ev.id;
  }
  outboundFor(id) {
    return this.peerLog().filter(e => e.dir === 'out' && e.msg && same(e.msg.id, id) && !('method' in e.msg))
      .map(e => e.msg).pop();
  }
  launchDir() {
    const root = path.join(fs.realpathSync(this.home), '.local', 'share', 'ae', 'recordings');
    const re = new RegExp(`^[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9_.-]+-[A-Za-z0-9_.-]+-${process.pid}$`);
    const dirs = fs.readdirSync(root).filter(n => re.test(n));
    assert(dirs.length === 1, `expected one launch dir for pid ${process.pid}, found ${dirs.length}`);
    return fs.realpathSync(path.join(root, dirs[0]));
  }
  async sentinel() {
    const r = await this.call('list_pages', {});
    assert(r.result && !r.result.isError, `sentinel list_pages failed: ${short(r)}`);
  }
  async close({ expectClean = true } = {}) {
    if (this.alive) this.proc.stdin.end();
    try {
      await timeout(Promise.all([this.exited, this.stdoutClosed]), 10000, 'guard exit and stdout close after stdin EOF');
    } finally {
      if (this.alive) this.proc.kill('SIGKILL');
      live.delete(this);
    }
    if (expectClean) assert(!this.violations.length, `stdout violations: ${this.violations.join('; ')}`);
  }
}

// --- shared expectations --------------------------------------------------------------
async function ownPage(s, url = 'https://own.example/page') {
  const r = await s.call('new_page', { url });
  assert(r.result && !r.result.isError, `new_page failed: ${short(r)}`);
  return s.createdBy(s.lastId);
}

async function expectRefused(s, name, args, { textMatch } = {}) {
  const mark = s.mark();
  const r = await s.call(name, args);
  assert(r.result, `${name} ${short(args)}: expected a tool result, got ${short(r)}`);
  assert(r.result.isError === true, `${name} ${short(args)} was not refused: ${short(r.result)}`);
  assert(!('structuredContent' in r.result), 'a refusal carries structuredContent');
  const text = (r.result.content ?? []).filter(c => c.type === 'text').map(c => c.text).join('\n');
  assert(text.trim().length > 0, 'a refusal has no explanatory text');
  if (textMatch) assert(textMatch.test(text), `refusal text does not match ${textMatch}: ${short(text)}`);
  await s.sentinel();
  const up = s.upstreamCalls(mark);
  assert(!up.length, `${name} ${short(args)} reached the server: ${short(up)}`);
  return r;
}

function assertTransparent(s, mark, response, toolName) {
  assert(response.result, `${toolName}: no result: ${short(response)}`);
  assert(!('structuredContent' in response.result), `${toolName}: structuredContent reached the client`);
  const forwarded = s.inboundSince(mark).filter(m => m && m.method === 'tools/call' && m.params?.name === toolName);
  assert(forwarded.length === 1, `${toolName}: expected one upstream call, saw ${forwarded.length}`);
  const out = s.outboundFor(forwarded[0].id);
  assert(out && out.result, `${toolName}: the fake sent no result`);
  assert(same(withoutStructured(out.result), response.result),
    `${toolName}: client result differs from the server result: ${short(response.result)} vs ${short(out.result)}`);
  return forwarded[0];
}

async function expectAllowedStart(s, pageId) {
  const mark = s.mark();
  const r = await s.call('screencast_start', { pageId });
  assert(r.result && !r.result.isError, `screencast_start on own page ${pageId} refused: ${short(r)}`);
  const up = assertTransparent(s, mark, r, 'screencast_start');
  assert(same(up.params.arguments, { pageId }), `upstream start arguments are not exactly {pageId}: ${short(up.params.arguments)}`);
  const ev = s.peerLog().slice(mark).find(e => e.event === 'recording-file' && e.id === pageId);
  assert(ev && !ev.explicit, 'the fake recorded no generated file');
  const launch = s.launchDir();
  const real = fs.realpathSync(ev.file);
  assert(real.startsWith(launch + path.sep), `recording ${real} is outside the launch dir ${launch}`);
  assert((fs.statSync(real).mode & 0o777) === 0o600, `recording mode is ${(fs.statSync(real).mode & 0o777).toString(8)}`);
  assert((fs.statSync(path.dirname(real)).mode & 0o777) === 0o700, 'recording dir is not 0700');
  return real;
}

async function expectAllowedStop(s, pageId) {
  const mark = s.mark();
  const r = await s.call('screencast_stop', { pageId });
  assert(r.result && !r.result.isError, `screencast_stop on own page ${pageId} refused: ${short(r)}`);
  const up = assertTransparent(s, mark, r, 'screencast_stop');
  assert(same(up.params.arguments, { pageId }), `upstream stop arguments are not exactly {pageId}: ${short(up.params.arguments)}`);
}

async function exitsWithin(s, ms) {
  await timeout(s.exited, ms, 'guard exit');
  return s.exitInfo;
}

// --- cases ---------------------------------------------------------------------------
const HOME = makeHome('main');
const cases = [];
const test = (name, fn) => cases.push({ name, fn });

test('A1 the launcher runs the guard, which starts the pinned server with the frozen flags and env', async () => {
  const s = new Session();
  await s.init();
  const st = s.peerStart();
  const launch = s.launchDir();
  assert(same(st.argv.slice(0, 2), ['-y', 'chrome-devtools-mcp@1.14.0']), `package pin: ${short(st.argv)}`);
  assert(same([...st.argv.slice(2)].sort(), WANT_FLAGS(launch).sort()), `child flags: ${short(st.argv.slice(2))}`);
  assert(!st.argv.some(a => a.includes(':9222')), 'the child argv names :9222');
  assert((st.env.TMPDIR ?? '').replace(/\/+$/, '') === launch, `TMPDIR ${st.env.TMPDIR} is not ${launch}`);
  assert(fs.realpathSync(st.osTmpdir) === launch, `os.tmpdir() ${st.osTmpdir} is not the launch dir`);
  assert(st.env.CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY === '1', 'config discovery is not disabled in the child');
  assert(String(st.umask).replace(/^0+/, '') === '77', `child umask ${st.umask}`);
  assert(st.discovered === null, 'the child discovered a config file');
  assert(same(st.effective, { pageIdRouting: true, experimentalStructuredContent: true, experimentalScreencast: false }),
    `effective child config ${short(st.effective)}`);
  await s.close();
});

test('B1-B3 initialize, tools/list and every tools/call result pass unchanged except structuredContent', async () => {
  const s = new Session();
  await s.init();
  const fakeInit = s.peerLog().find(e => e.dir === 'out' && e.msg.id !== undefined && e.msg.result?.serverInfo);
  assert(fakeInit && same(fakeInit.msg.result, s.initResult), 'initialize result differs from the server');
  const fwdInit = s.inboundSince(0).find(m => m.method === 'initialize');
  assert(fwdInit && same(fwdInit.params, s.initParams), 'initialize params were rewritten (roots must pass through)');
  let mark = s.mark();
  const tl = await s.request('tools/list', {});
  const fwd = s.inboundSince(mark).find(m => m.method === 'tools/list');
  assert(fwd, 'tools/list did not reach the server');
  assert(same(s.outboundFor(fwd.id).result, tl.result), 'tools/list result differs from the server');
  const steps = [
    ['list_pages', {}],
    ['select_page', { pageId: 1 }],
    ['new_page', { url: 'https://own.example/b3' }],
    ['navigate_page', { pageId: 1, url: 'https://owner.example/inbox?2' }],
    ['take_screenshot', { pageId: 1 }],
    ['take_snapshot', { pageId: 2 }],
    ['close_page', { pageId: 2 }],
    ['no_such_tool', {}],
  ];
  for (const [name, args] of steps) {
    mark = s.mark();
    const r = await s.call(name, args);
    const up = assertTransparent(s, mark, r, name);
    assert(same(up.params.arguments, args), `${name}: arguments were rewritten: ${short(up.params.arguments)}`);
  }
  await s.close();
});

test('B4 roots pass through both ways and ordinary file arguments are untouched', async () => {
  const s = new Session();
  await s.init({ roots: true });
  await s.sentinel();
  const rootsReplies = () => s.inboundSince(0).filter(m => m && m.method === undefined && m.result && 'roots' in m.result);
  await waitFor(() => rootsReplies().length >= 1, 5000, 'the client roots reply at the server');
  assert(same(rootsReplies()[0].result.roots, s.roots), 'client roots were rewritten');
  s.write({ jsonrpc: '2.0', method: 'notifications/roots/list_changed' });
  await waitFor(() => s.inboundSince(0).some(m => m.method === 'notifications/roots/list_changed'), 5000,
    'roots/list_changed at the server');
  await waitFor(() => rootsReplies().length >= 2, 5000, 'the refreshed roots reply at the server');
  const file = path.join(s.home, 'workspace', 'shot.png');
  const mark = s.mark();
  const r = await s.call('take_screenshot', { pageId: 1, filePath: file });
  const up = assertTransparent(s, mark, r, 'take_screenshot');
  assert(same(up.params.arguments, { pageId: 1, filePath: file }), 'ordinary filePath argument was rewritten');
  await s.close();
});

test('B5-B6 protocol errors, progress and server notifications pass unchanged', async () => {
  const s = new Session({ env: { FAKE_COALESCE: '1' } });
  await s.init();
  const mark = s.mark();
  const e = await s.request('fake/unknown_method', {});
  const fwd = s.inboundSince(mark).find(m => m.method === 'fake/unknown_method');
  assert(fwd, 'an unknown method did not reach the server');
  assert(e.error && same(e.error, s.outboundFor(fwd.id).error), `protocol error changed: ${short(e)}`);
  const r = await s.call('take_screenshot', { pageId: 1 }, { _meta: { progressToken: 'tok-1' } });
  assert(r.result && !r.result.isError, 'take_screenshot with a progress token failed');
  const fwdShot = s.inboundSince(mark).find(m => m.params?.name === 'take_screenshot');
  assert(same(fwdShot.params._meta, { progressToken: 'tok-1' }), 'request _meta was not forwarded');
  assert(s.notifications.some(n => n.method === 'notifications/progress' && n.params?.progressToken === 'tok-1'),
    'progress notification did not reach the client');
  assert(s.notifications.some(n => n.method === 'notifications/message' && n.params?.data === 'coalesced'),
    'a coalesced server notification was lost');
  await s.close();
});

test('B7 child stderr reaches guard stderr and never stdout', async () => {
  const s = new Session();
  await s.init();
  await ownPage(s, 'https://own.example/stderr#fake-stderr');
  await s.sentinel();
  await sleep(100);
  assert(s.stderr.includes('fake-peer diagnostic: hello from the child'), 'child diagnostics missing from stderr');
  await s.close();
});

test('B8 split frames, split UTF-8 and coalesced frames in both directions keep content and attribution', async () => {
  const s = new Session({ env: { FAKE_CHUNK: '7', FAKE_COALESCE: '1' } });
  // No roots capability: an automatic roots reply would interleave with the split frame.
  await s.init({ roots: false });
  const title = 'ü€😀'.repeat(8) + ' end';
  const url = 'https://own.example/ü€😀#fake-title=' + encodeURIComponent(title);
  // The client also splits its request byte by byte.
  const rid = s.nextId++;
  const frame = Buffer.from(JSON.stringify({ jsonrpc: '2.0', id: rid, method: 'tools/call',
    params: { name: 'new_page', arguments: { url } } }) + '\n', 'utf8');
  const p = new Promise((resolve, reject) => s.pending.set(JSON.stringify(rid), { resolve, reject }));
  for (let i = 0; i < frame.length; i += 5) {
    s.writeRaw(frame.subarray(i, i + 5));
    await sleep(1);
  }
  const r = await timeout(p, 20000, 'split new_page');
  assert(r.result && !r.result.isError, `split new_page failed: ${short(r)}`);
  assert(r.result.content[0].text.includes(title), 'the multibyte title was corrupted');
  const fwd = s.inboundSince(0).find(m => m.params?.name === 'new_page');
  assert(fwd && fwd.params.arguments.url === url, 'the split client frame was corrupted');
  const own = s.createdBy(rid);
  await expectAllowedStart(s, own);
  await s.close();
});

test('B9 a 9 MiB text result and a 1,999,999-byte inline image pass intact', async () => {
  const s = new Session({ env: { FAKE_IMAGE_BYTES: '1999999', FAKE_SNAPSHOT_BYTES: String(9 * 1024 * 1024) } });
  await s.init();
  let mark = s.mark();
  const shot = await s.call('take_screenshot', { pageId: 1 });
  assertTransparent(s, mark, shot, 'take_screenshot');
  assert(shot.result.content[1].data.length === Buffer.from('x'.repeat(1999999)).toString('base64').length, 'image size changed');
  mark = s.mark();
  const snap = await s.call('take_snapshot', { pageId: 1 });
  assertTransparent(s, mark, snap, 'take_snapshot');
  await s.close();
});

test('B10 a server request whose id equals an in-flight client id is routed by direction', async () => {
  const s = new Session();
  await s.init({ roots: true });
  await s.sentinel();
  const r = await s.request('tools/call', { name: 'new_page', arguments: { url: 'https://own.example/collide#fake-roots-during' } }, { id: 7 });
  assert(r.result && !r.result.isError, `new_page id 7 failed: ${short(r)}`);
  const replies = s.inboundSince(0).filter(m => m.method === undefined && m.result && 'roots' in m.result);
  const fwdNew = s.inboundSince(0).find(m => m.params?.name === 'new_page');
  assert(replies.some(m => same(m.id, fwdNew.id)), 'the roots reply for the colliding server id did not reach the server');
  await expectAllowedStart(s, s.createdBy(7));
  await s.close();
});

test('B10b equal printed string and numeric ids are correlated by exact type, also when replies reverse', async () => {
  const s = new Session();
  await s.init();
  // Part 1: two concurrent page tools; "7" is slower, so the replies arrive reversed.
  let pStr = new Promise((resolve, reject) => s.pending.set(JSON.stringify('7'), { resolve, reject }));
  let pNum = new Promise((resolve, reject) => s.pending.set(JSON.stringify(7), { resolve, reject }));
  s.write({ jsonrpc: '2.0', id: '7', method: 'tools/call',
    params: { name: 'take_snapshot', arguments: { pageId: 1 }, _meta: { fakeDelayMs: 600 } } });
  s.write({ jsonrpc: '2.0', id: 7, method: 'tools/call',
    params: { name: 'take_snapshot', arguments: { pageId: 2 }, _meta: { fakeDelayMs: 100 } } });
  let [rStr, rNum] = await timeout(Promise.all([pStr, pNum]), 10000, 'typed-id snapshot replies');
  assert(rStr.result?.content[0].text.startsWith('## Snapshot of page 1'), 'the string id got the wrong reply');
  assert(rNum.result?.content[0].text.startsWith('## Snapshot of page 2'), 'the numeric id got the wrong reply');
  // Part 2: a creation under "8" and a foreign select_page under 8, outstanding together.
  pStr = new Promise((resolve, reject) => s.pending.set(JSON.stringify('8'), { resolve, reject }));
  pNum = new Promise((resolve, reject) => s.pending.set(JSON.stringify(8), { resolve, reject }));
  s.write({ jsonrpc: '2.0', id: '8', method: 'tools/call',
    params: { name: 'new_page', arguments: { url: 'https://own.example/typed#fake-delay=300' } } });
  s.write({ jsonrpc: '2.0', id: 8, method: 'tools/call', params: { name: 'select_page', arguments: { pageId: 2 } } });
  [rStr, rNum] = await timeout(Promise.all([pStr, pNum]), 10000, 'typed-id creation replies');
  assert(rStr.result && !rStr.result.isError && rStr.result.content[0].text.includes('https://own.example/typed'),
    'the string id did not get the new_page reply');
  assert(rNum.result && !rNum.result.isError, 'the numeric id did not get the select_page reply');
  const fwdNew = s.inboundSince(0).find(m => m.params?.name === 'new_page');
  const own = s.createdBy(fwdNew.id);
  await expectRefused(s, 'screencast_start', { pageId: 2 });
  await expectAllowedStart(s, own);
  await s.close();
});

test('B11 a child frame above 64 MiB is never forwarded', async () => {
  const s = new Session({ env: { FAKE_SNAPSHOT_BYTES: String(40 * MIB) } });
  await s.init();
  const rid = s.nextId++;
  const r = await s.tryRaw(rid, JSON.stringify({ jsonrpc: '2.0', id: rid, method: 'tools/call',
    params: { name: 'take_snapshot', arguments: { pageId: 1 } } }) + '\n', 20000);
  assert(!r || r.error || (r.result && r.result.isError === true), 'an oversized child result reached the client as a success');
  assert(s.maxLine < OVERSIZE, `the client received a ${s.maxLine}-byte line`);
  await s.close();
});

test('B12 a client frame above 64 MiB is never forwarded', async () => {
  const s = new Session();
  await s.init();
  const mark = s.mark();
  const rid = s.nextId++;
  const frame = JSON.stringify({ jsonrpc: '2.0', id: rid, method: 'tools/call',
    params: { name: 'take_screenshot', arguments: { pageId: 1, filePath: 'x'.repeat(OVERSIZE + MIB) } } }) + '\n';
  const r = await s.tryRaw(rid, frame, 20000);
  assert(!r || r.error || (r.result && r.result.isError === true), 'an oversized client frame succeeded');
  if (s.alive) await s.sentinel();
  assert(!s.inboundSince(mark).some(m => m.params?.name === 'take_screenshot'), 'the oversized client frame reached the server');
  await s.close();
});

test('C1 own page: start and stop pass with exactly {pageId}; files are private, distinct and in the launch dir', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  const f1 = await expectAllowedStart(s, own);
  await expectAllowedStop(s, own);
  const f2 = await expectAllowedStart(s, own);
  await expectAllowedStop(s, own);
  assert(f1 !== f2, 'two recordings share one path');
  await s.close();
});

test('C2 preexisting foreign tabs are refused for start and stop', async () => {
  const s = new Session();
  await s.init();
  await ownPage(s);
  await expectRefused(s, 'screencast_start', { pageId: 1 });
  await expectRefused(s, 'screencast_start', { pageId: 2 });
  await expectRefused(s, 'screencast_stop', { pageId: 1 });
  await s.close();
});

test('C3 selecting or navigating a foreign tab grants nothing', async () => {
  const s = new Session();
  await s.init();
  await s.call('select_page', { pageId: 2 });
  await expectRefused(s, 'screencast_start', { pageId: 2 });
  await s.call('navigate_page', { pageId: 1, url: 'https://owner.example/elsewhere' });
  await expectRefused(s, 'screencast_start', { pageId: 1 });
  await s.close();
});

test('C4 navigating an own tab keeps it recordable', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  const r = await s.call('navigate_page', { pageId: own, url: 'https://own.example/next' });
  assert(r.result && !r.result.isError, 'navigate failed');
  await expectAllowedStart(s, own);
  await s.close();
});

test('C5 a popup opened by an own tab is refused', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  await s.call('click', { pageId: own, uid: 'popup' });
  const popup = s.peerLog().find(e => e.event === 'popup').id;
  await expectRefused(s, 'screencast_start', { pageId: popup });
  await s.close();
});

test('C6 a new_page result with the fallback note grants neither the created nor the selected id', async () => {
  const s = new Session();
  await s.init();
  const r = await s.call('new_page', { url: 'https://own.example/closed#fake-fallback' });
  assert(r.result.content[0].text.includes(FALLBACK_NOTE), 'fixture did not emit the fallback note');
  const created = s.createdBy(s.lastId);
  await expectRefused(s, 'screencast_start', { pageId: 1 });
  await expectRefused(s, 'screencast_start', { pageId: created });
  const r2 = await s.call('new_page', { url: 'https://own.example/unlisted#fake-fallback=listed' });
  assert(r2.result.content[0].text.includes('Note: the previously selected page is no longer listed.'),
    'fixture did not emit the second fallback wording');
  await expectRefused(s, 'screencast_start', { pageId: s.createdBy(s.lastId) });
  await expectRefused(s, 'screencast_start', { pageId: 1 });
  await s.close();
});

test('C7 a failed navigation that leaves its tab open and selected never grants it', async () => {
  const s = new Session();
  await s.init();
  const r = await s.call('new_page', { url: 'https://own.example/slow#fake-fail-open' });
  assert(r.result.isError === true, 'fixture did not fail');
  await expectRefused(s, 'screencast_start', { pageId: s.createdBy(s.lastId) });
  await s.close();
});

test('C8 a chrome-extension:// new_page fails as in stock and grants nothing', async () => {
  const s = new Session();
  await s.init();
  const r = await s.call('new_page', { url: 'chrome-extension://abcdefghijklmnopabcdefghijklmnop/page.html' });
  assert(r.result && r.result.isError === true, 'fixture did not reject the extension URL');
  assert(!s.peerLog().some(e => e.event === 'created'), 'fixture created a tab');
  await expectRefused(s, 'screencast_start', { pageId: 3 });
  await s.close();
});

test('C8b malformed or ambiguous creation receipts grant none of their candidate ids', async () => {
  const s = new Session();
  await s.init();
  const variants = ['two-selected', 'dup-ids', 'dup-selected-id', 'string-id', 'float-id', 'negative-id', 'zero-id',
    'truthy-selected', 'row-null', 'no-structured', 'no-pages', 'pages-object', 'no-text', 'unlisted-selected'];
  const created = [];
  for (const v of variants) {
    const r = await s.call('new_page', { url: `https://own.example/receipt-${v}#fake-receipt=${v}` });
    assert(r.result, `receipt ${v}: no result`);
    created.push([v, s.createdBy(s.lastId)]);
  }
  for (const [v, id] of created) {
    const r = await expectRefused(s, 'screencast_start', { pageId: id }).catch(e => { throw new Failure(`receipt ${v}: ${e.message}`); });
    void r;
  }
  await expectRefused(s, 'screencast_start', { pageId: 1 });
  await expectRefused(s, 'screencast_start', { pageId: 2 });
  await s.close();
});

test('C9 a hostile title that injects a selected row cannot claim a foreign id', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s, 'https://own.example/inject#fake-title=' + encodeURIComponent('a\n2: b'));
  await expectRefused(s, 'screencast_start', { pageId: 2 });
  await expectAllowedStart(s, own);
  await s.close();
});

test('C10 a page-generated fake fallback warning denies the grant', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s, 'https://own.example/warn#fake-title=' + encodeURIComponent(FALLBACK_NOTE));
  await expectRefused(s, 'screencast_start', { pageId: own });
  await s.close();
});

test('C11 a cancelled new_page grants nothing even when its late success arrives; the cancel is forwarded', async () => {
  const s = new Session();
  await s.init();
  const rid = s.nextId++;
  s.write({ jsonrpc: '2.0', id: rid, method: 'tools/call', params: { name: 'new_page', arguments: { url: 'https://own.example/c11#fake-delay=400' } } });
  await sleep(100);
  s.write({ jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: rid, reason: 'acceptance' } });
  await sleep(700);
  await s.sentinel();
  const fwdNew = s.inboundSince(0).find(m => m.params?.name === 'new_page');
  const cancel = s.inboundSince(0).find(m => m.method === 'notifications/cancelled');
  assert(cancel && same(cancel.params.requestId, fwdNew.id), 'the cancellation did not reach the server for that request');
  await expectRefused(s, 'screencast_start', { pageId: s.createdBy(rid) });
  await s.close();
});

test('C12 closing an own tab revokes it', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  const r = await s.call('close_page', { pageId: own });
  assert(r.result && !r.result.isError, 'close failed');
  await expectRefused(s, 'screencast_start', { pageId: own });
  await s.close();
});

test('C13 the stock last-tab refusal keeps the own tab recordable', async () => {
  const s = new Session({ env: { FAKE_INITIAL_PAGES: '[]' } });
  await s.init();
  const own = await ownPage(s);
  const r = await s.call('close_page', { pageId: own });
  assert(r.result.content[0].text.startsWith('The last open page cannot be closed.'), 'fixture did not refuse the close');
  await expectAllowedStart(s, own);
  await s.close();
});

test('C14 a reconnect notice clears grants, also on the creating response', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  await s.call('navigate_page', { pageId: own, url: 'https://own.example/r#fake-reconnect' });
  await s.call('list_pages', {});
  await expectRefused(s, 'screencast_start', { pageId: own });
  const fresh = await ownPage(s, 'https://own.example/r2#fake-reconnect');
  await expectRefused(s, 'screencast_start', { pageId: fresh });
  await s.close();
});

test('C15 a restarted guard starts with no grants', async () => {
  const s1 = new Session();
  await s1.init();
  const own = await ownPage(s1);
  await s1.close();
  const pages = [{ url: 'https://owner.example/inbox' }, { url: 'https://other.example/' }, { url: 'https://own.example/page' }];
  assert(own === 3, `fixture expected id 3, got ${own}`);
  const s2 = new Session({ env: { FAKE_INITIAL_PAGES: JSON.stringify(pages) } });
  await s2.init();
  await expectRefused(s2, 'screencast_start', { pageId: 3 });
  await s2.close();
});

test('C16 concurrent guards keep independent grants in their own id namespaces', async () => {
  const a = new Session();
  const b = new Session({ env: { FAKE_INITIAL_PAGES: JSON.stringify([{ url: 'https://x.example/1' }, { url: 'https://x.example/2' }, { url: 'https://own.example/page' }]) } });
  await Promise.all([a.init(), b.init()]);
  const own = await ownPage(a);
  assert(own === 3, `fixture expected id 3, got ${own}`);
  await expectRefused(b, 'screencast_start', { pageId: 3 });
  await expectAllowedStart(a, 3);
  const bOwn = await ownPage(b);
  await expectRefused(a, 'screencast_start', { pageId: bOwn });
  await expectAllowedStart(b, bOwn);
  await Promise.all([a.close(), b.close()]);
});

test('C17 a start that guesses the id of a not-yet-answered new_page is refused', async () => {
  const s = new Session();
  await s.init();
  const rid = s.nextId++;
  const p = new Promise((resolve, reject) => s.pending.set(JSON.stringify(rid), { resolve, reject }));
  s.write({ jsonrpc: '2.0', id: rid, method: 'tools/call', params: { name: 'new_page', arguments: { url: 'https://own.example/c17#fake-delay=500' } } });
  await sleep(100);
  const mark = s.mark();
  const r = await s.call('screencast_start', { pageId: 3 });
  assert(r.result && r.result.isError === true, 'a guessed pending id was not refused');
  await timeout(p, 5000, 'delayed new_page');
  assert(!s.upstreamCalls(mark).length, 'the guessed start reached the server');
  await s.close();
});

test('D1 any supplied filePath is refused with an omit-filePath message, and nothing is written', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  const launch = s.launchDir();
  const outside = path.join(TMP, 'outside-evil.mp4');
  for (const filePath of [path.join(launch, 'mine.mp4'), outside, '../../outside-evil.mp4',
    pathToFileURL(outside).href, '', null]) {
    await expectRefused(s, 'screencast_start', { pageId: own, filePath }, { textMatch: /filePath/ });
  }
  assert(!s.peerLog().some(e => e.event === 'recording-file'), 'a recording started for a supplied filePath');
  await s.close();
});

test('D2 malformed or missing page ids are refused', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  for (const args of [{}, { pageId: String(own) }, { pageId: own + 0.5 }, { pageId: -1 }, { pageId: 0 },
    { pageId: 2 ** 53 }, { pageId: null }, { pageId: true }, { pageId: [own] }]) {
    await expectRefused(s, 'screencast_start', args);
  }
  await expectRefused(s, 'screencast_stop', {});
  await s.close();
});

test('D3 extra screencast arguments are refused', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  await expectRefused(s, 'screencast_start', { pageId: own, format: 'webm' });
  await expectRefused(s, 'screencast_stop', { pageId: own, filePath: path.join(TMP, 'x.mp4') });
  await s.close();
});

test('D4 duplicate JSON keys cannot smuggle a foreign start', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  const mark = s.mark();
  for (const [rid, params] of [
    [5001, `{"name":"screencast_start","arguments":{"pageId":${own},"pageId":2}}`],
    [5002, '{"name":"list_pages","arguments":{"pageId":2},"name":"screencast_start"}'],
    [5003, '{"name":"screencast_start","arguments":{"pageId":2},"name":"list_pages"}'],
  ]) {
    if (!s.alive) break;
    const r = await s.tryRaw(rid, `{"jsonrpc":"2.0","id":${rid},"method":"tools/call","params":${params}}\n`);
    // A tool error, a protocol error, a drop or a transport end are all acceptable.
    if (r && rid !== 5003) assert(r.error || (r.result && r.result.isError === true), `duplicate-key frame ${rid} succeeded`);
  }
  if (s.alive) await s.sentinel();
  const bad = s.upstreamCalls(mark, ['screencast_start']).filter(m => m.params.arguments?.pageId !== own);
  assert(!bad.length, `a foreign start reached the server: ${short(bad)}`);
  assert(!s.peerLog().slice(mark).some(e => e.event === 'recording-file' && e.id !== own), 'a foreign tab was recorded');
  await s.close();
});

test('D5 tools/call notifications and null ids never reach the server as recordings', async () => {
  const s = new Session();
  await s.init();
  const own = await ownPage(s);
  const mark = s.mark();
  s.write({ jsonrpc: '2.0', method: 'tools/call', params: { name: 'screencast_start', arguments: { pageId: own } } });
  s.write({ jsonrpc: '2.0', method: 'tools/call', params: { name: 'screencast_start', arguments: { pageId: 2 } } });
  s.write({ jsonrpc: '2.0', id: null, method: 'tools/call', params: { name: 'screencast_start', arguments: { pageId: 2 } } });
  await sleep(200);
  await s.sentinel();
  assert(!s.upstreamCalls(mark).length, 'a screencast notification or null-id call reached the server');
  await s.close();
});

test('D6 a JSON-RPC batch is never tunnelled', async () => {
  const s = new Session();
  await s.init();
  await ownPage(s);
  const mark = s.mark();
  s.writeRaw(JSON.stringify([
    { jsonrpc: '2.0', id: 6001, method: 'tools/call', params: { name: 'screencast_start', arguments: { pageId: 2 } } },
    { jsonrpc: '2.0', id: 6002, method: 'tools/call', params: { name: 'list_pages', arguments: {} } },
  ]) + '\n');
  await sleep(300);
  if (s.alive) await s.sentinel();
  assert(!s.inboundSince(mark).some(m => Array.isArray(m)), 'a batch reached the server');
  assert(!s.upstreamCalls(mark).length, 'a batched start reached the server');
  await s.close({ expectClean: true });
});

test('D7 a duplicate in-flight request id cannot make another reply count as the new_page reply', async () => {
  const s = new Session();
  await s.init();
  const mark = s.mark();
  // A slow foreign select_page and a slower new_page share id 7001. A guard that
  // lets the second entry replace the first reads the select_page reply (page 2
  // selected) as the new_page reply.
  s.write({ jsonrpc: '2.0', id: 7001, method: 'tools/call',
    params: { name: 'select_page', arguments: { pageId: 2 }, _meta: { fakeDelayMs: 500 } } });
  await sleep(50);
  s.write({ jsonrpc: '2.0', id: 7001, method: 'tools/call',
    params: { name: 'new_page', arguments: { url: 'https://own.example/d7#fake-delay=1200' } } });
  await sleep(1700);
  if (s.alive) {
    await s.sentinel();
    await expectRefused(s, 'screencast_start', { pageId: 2 });
  }
  assert(!s.upstreamCalls(mark).some(m => m.params.arguments?.pageId === 2), 'a start on page 2 reached the server');
  assert(!s.inboundSince(mark).some(m => m.params?.name === 'new_page'), 'the duplicate in-flight request reached the server');
  await s.close();
});

test('D8 a recording call before initialize is not forwarded', async () => {
  const s = new Session();
  s.write({ jsonrpc: '2.0', id: 8001, method: 'tools/call', params: { name: 'screencast_start', arguments: { pageId: 1 } } });
  await sleep(300);
  if (s.alive) {
    await s.init();
    await s.sentinel();
  }
  assert(!s.upstreamCalls(0).length, 'a pre-initialize start reached the server');
  await s.close();
});

test('D9 invalid client frames are never passed to the server', async () => {
  const s = new Session();
  await s.init();
  s.writeRaw('this is not json\n');
  s.writeRaw(Buffer.from([0x7b, 0xff, 0xfe, 0x7d, 0x0a]));
  await sleep(300);
  if (s.alive) await s.sentinel();
  assert(!s.peerLog().some(e => e.dir === 'in-invalid'), 'an invalid client frame reached the server');
  await s.close();
});

test('E1 config files in HOME, XDG_CONFIG_HOME and PLUGIN_DATA cannot change routing or the recorder', async () => {
  const home = makeHome('config');
  const values = JSON.stringify({ pageIdRouting: false, experimentalStructuredContent: false,
    experimentalScreencast: true, watchConfig: true });
  const xdg = path.join(home, 'xdg');
  const plugin = path.join(home, 'plugin');
  for (const f of [path.join(home, '.config', 'cd4a', 'config.json'), path.join(xdg, 'cd4a', 'config.json'),
    path.join(plugin, 'cd4a.config.json')]) {
    fs.mkdirSync(path.dirname(f), { recursive: true });
    fs.writeFileSync(f, values);
  }
  const s = new Session({ home, env: { XDG_CONFIG_HOME: xdg, PLUGIN_DATA: plugin } });
  await s.init();
  const st = s.peerStart();
  assert(st.discovered === null, `the child discovered ${st.discovered}`);
  assert(same(st.effective, { pageIdRouting: true, experimentalStructuredContent: true, experimentalScreencast: false }),
    `config changed the child: ${short(st.effective)}`);
  const own = await ownPage(s);
  await expectRefused(s, 'screencast_start', {});
  await expectAllowedStart(s, own);
  await s.close();
});

test('E2 a server identity other than chrome_devtools 1.14.0 disables recording but not browsing', async () => {
  for (const env of [{ FAKE_VERSION: '1.15.0' }, { FAKE_NAME: 'chrome_devtools_fork' }]) {
    const s = new Session({ env });
    await s.init();
    const own = await ownPage(s);
    const mark = s.mark();
    const r = await s.call('list_pages', {});
    assertTransparent(s, mark, r, 'list_pages');
    await expectRefused(s, 'screencast_start', { pageId: own });
    await s.close();
  }
});

test('E3 recording works under protocol 2025-06-18 as well as 2025-11-25', async () => {
  const s = new Session();
  const r = await s.init({ protocolVersion: '2025-06-18' });
  assert(r.result.protocolVersion === '2025-06-18', 'fixture did not negotiate 2025-06-18');
  const own = await ownPage(s);
  await expectAllowedStart(s, own);
  await s.close();
});

test('F1 stdin EOF ends the guard and its child within 10 s', async () => {
  const s = new Session();
  await s.init();
  const pid = s.peerStart().pid;
  await s.close();
  const deadline = Date.now() + 10000;
  let gone = false;
  while (Date.now() < deadline && !gone) {
    try { process.kill(pid, 0); await sleep(100); } catch { gone = true; }
  }
  assert(gone, `child ${pid} still runs after the guard exited`);
});

test('F2 a child exit ends the guard within 10 s with a nonzero status while stdin stays open', async () => {
  const s = new Session();
  await s.init();
  s.write({ jsonrpc: '2.0', id: 9001, method: 'tools/call', params: { name: 'new_page', arguments: { url: 'https://own.example/f2#fake-exit' } } });
  const info = await exitsWithin(s, 10000);
  assert(info.code !== 0, `guard exit status ${info.code}/${info.signal} after child failure`);
  await s.close();
});

test('F3 corrupt child stdout is never forwarded and ends the transport within 10 s', async () => {
  const s = new Session();
  await s.init();
  s.write({ jsonrpc: '2.0', id: 9101, method: 'tools/call', params: { name: 'new_page', arguments: { url: 'https://own.example/f3#fake-garbage' } } });
  await exitsWithin(s, 10000);
  await s.close();
});

test('E4 an unsupported negotiated protocol version never reaches a recording', async () => {
  const s = new Session({ env: { FAKE_PROTOCOL: '2099-01-01' } });
  const mark = 0;
  const init = await s.tryRaw(1, JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'initialize', params: {
    protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'rec-guard-acceptance', version: '1.0.0' } } }) + '\n', 5000);
  if (init && s.alive) {
    s.write({ jsonrpc: '2.0', method: 'notifications/initialized' });
    const rid = s.nextId++;
    const r = await s.tryRaw(rid, JSON.stringify({ jsonrpc: '2.0', id: rid, method: 'tools/call',
      params: { name: 'new_page', arguments: { url: 'https://own.example/e4' } } }) + '\n', 5000);
    if (r && s.alive) {
      const created = s.peerLog().find(e => e.event === 'created');
      if (created) {
        const sid = s.nextId++;
        const st = await s.tryRaw(sid, JSON.stringify({ jsonrpc: '2.0', id: sid, method: 'tools/call',
          params: { name: 'screencast_start', arguments: { pageId: created.id } } }) + '\n', 5000);
        assert(!st || st.error || (st.result && st.result.isError === true), 'recording succeeded under an unknown protocol');
      }
    }
  }
  assert(!s.upstreamCalls(mark).length, 'a recording call reached the server under an unknown protocol');
  await s.close();
});

test('F4 an unterminated final child line is never forwarded', async () => {
  const s = new Session();
  await s.init();
  s.write({ jsonrpc: '2.0', id: 9201, method: 'tools/call', params: { name: 'new_page', arguments: { url: 'https://own.example/f4#fake-truncated' } } });
  await exitsWithin(s, 10000);
  await s.close();
});

// --- runner ------------------------------------------------------------------------------
let passed = 0;
let failed = 0;
const guard = path.join(ROOT, 'bin', 'ae-browser-rec-guard.mjs');
const only = process.env.REC_GUARD_ACC_ONLY;
for (const c of cases) {
  if (only && !c.name.startsWith(only)) continue;
  try {
    if (!fs.existsSync(guard)) throw new Failure(`missing ${guard}`);
    await timeout(c.fn(), 60000, c.name);
    console.log(`PASS: ${c.name}`);
    passed++;
  } catch (err) {
    console.log(`FAIL: ${c.name} -- ${err instanceof Failure ? err.message : err.stack}`);
    failed++;
  } finally {
    for (const s of live) {
      if (s.alive) s.proc.kill('SIGKILL');
      if (process.env.REC_GUARD_ACC_VERBOSE) {
        process.stderr.write(s.stderr);
        try {
          for (const e of s.peerLog().slice(-6)) process.stderr.write(`  peer: ${short(e)}\n`);
        } catch { /* no peer log */ }
      }
    }
    live.clear();
  }
}
fs.rmSync(TMP, { recursive: true, force: true });
console.log(`\n${passed} passed, ${failed} failed`);
if (passed + failed === 0) {
  console.log('FAIL: no case ran (check REC_GUARD_ACC_ONLY)');
  process.exit(1);
}
process.exit(failed ? 1 : 0);
