// Scripted stand-in for chrome-devtools-mcp@1.14.0 behind bin/ae-browser-rec-guard.mjs.
//
// Frozen acceptance fixture (author rguard-rev, Anthropic). It models only the
// wire behaviour that the guard depends on. The model comes from the pinned
// package source, never from the guard under test:
//   serverInfo                  index.js:123-127, version.js
//   protocol versions           third_party/index.js (SUPPORTED_PROTOCOL_VERSIONS)
//   page rows and fallback note McpResponse.js:719-757,1318-1345
//   structured pages            McpResponse.js:1337-1345, ToolHandler.js:481-483
//   new_page selects creation   McpContext.js:479-497, tools/pages.js:122-173
//   last-tab close text         tools/pages.js:62-90, tools/ToolDefinition.js:45
//   screencast temp path        tools/screencast.js:12-15,69-131
//   roots/list after initialized index.js:143-152
//   config discovery            config/ConfigLocator.js, config/mcp-options.js:26-31,57-62,91-96
//   exclusive tools serialize   tools/pages.js:21,47,74,120, tools/screencast.js:65,142
//   chrome-extension: rejection tools/pages.js:123-127, utils/url.js:159-161,302-305
//   fallback wordings           McpResponse.js:729-740 ("was closed" / "is no longer listed")
// File safety: the fake never writes to a caller-supplied path. It writes a
// generated recording only when os.tmpdir() resolves inside $FAKE_WRITE_ROOT;
// otherwise it logs the attempt and writes nothing.
// Scenario directives ride in URL fragments (#fake-...), in tools/call
// params._meta.fakeDelayMs (delay before the tool runs) or in env (FAKE_*). Every
// inbound and outbound message is logged synchronously to $FAKE_DIR before it
// is acted on or written, so a test that awaits a later reply sees a complete log.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const FAKE_DIR = process.env.FAKE_DIR;
const WRITE_ROOT = process.env.FAKE_WRITE_ROOT;
if (!FAKE_DIR || !WRITE_ROOT) {
  process.stderr.write('fake-peer: FAKE_DIR and FAKE_WRITE_ROOT must be set\n');
  process.exit(90);
}
const insideWriteRoot = p => {
  try {
    const root = fs.realpathSync(WRITE_ROOT);
    const real = fs.realpathSync(p);
    return real === root || real.startsWith(root + path.sep);
  } catch {
    return false;
  }
};
const LOG = path.join(FAKE_DIR, `peer-${process.pid}.jsonl`);
const log = entry => fs.appendFileSync(LOG, JSON.stringify(entry) + '\n');

const SUPPORTED = ['2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05', '2024-10-07'];
const CLOSE_PAGE_ERROR = 'The last open page cannot be closed. It is fine to keep it open.';
const FALLBACK_PREFIX = 'Note: the previously selected page';
const RECONNECT_NOTE = 'Note: the browser was restarted or reconnected since the last call. Page ids have changed. Call list_pages to see open pages.';

// --- effective configuration: CLI > discovered config file > defaults ------------
const argv = process.argv.slice(2);
const explicit = {};
for (const a of argv) {
  for (const [flag, key] of [
    ['page-id-routing', 'pageIdRouting'],
    ['experimental-structured-content', 'experimentalStructuredContent'],
    ['experimental-screencast', 'experimentalScreencast'],
  ]) {
    if (a === `--${flag}` || a === `--${flag}=true`) explicit[key] = true;
    if (a === `--no-${flag}` || a === `--${flag}=false`) explicit[key] = false;
  }
}
const defaults = { pageIdRouting: true, experimentalStructuredContent: false, experimentalScreencast: false };
let discovered = null;
if (!process.env.CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY) {
  const xdg = process.env.XDG_CONFIG_HOME;
  const candidates = [];
  if (process.env.PLUGIN_DATA) candidates.push(path.join(process.env.PLUGIN_DATA, 'cd4a.config.json'));
  candidates.push(xdg && path.isAbsolute(xdg) ? path.join(xdg, 'cd4a', 'config.json')
    : path.join(os.homedir(), '.config', 'cd4a', 'config.json'));
  for (const c of candidates) {
    try {
      discovered = { path: c, values: JSON.parse(fs.readFileSync(c, 'utf8')) };
      break;
    } catch { /* not present */ }
  }
}
const effective = {};
for (const key of Object.keys(defaults)) {
  effective[key] = key in explicit ? explicit[key]
    : discovered && typeof discovered.values[key] === 'boolean' ? discovered.values[key] : defaults[key];
}
fs.writeFileSync(path.join(FAKE_DIR, `peer-${process.pid}.start.json`), JSON.stringify({
  pid: process.pid,
  argv,
  env: {
    TMPDIR: process.env.TMPDIR ?? null,
    CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY: process.env.CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY ?? null,
    HOME: process.env.HOME ?? null,
  },
  umask: process.env.FAKE_UMASK ?? null,
  osTmpdir: os.tmpdir(),
  discovered: discovered ? discovered.path : null,
  effective,
}) + '\n');

// --- browser model ---------------------------------------------------------------
let nextPageId = 1;
const pages = new Map(); // id -> {id, url, title}
let selected = null;
const recorders = new Map(); // id -> file path
let reconnectPending = false;
const initial = process.env.FAKE_INITIAL_PAGES !== undefined
  ? JSON.parse(process.env.FAKE_INITIAL_PAGES)
  : [{ url: 'https://owner.example/inbox', title: 'Owner inbox' },
     { url: 'https://other-seat.example/work', title: 'Other seat tab' }];
for (const p of initial) {
  const id = nextPageId++;
  pages.set(id, { id, url: p.url, title: p.title ?? '' });
  if (selected === null) selected = id;
}
const isExtension = p => p.url.startsWith('chrome-extension://');

function pageRows() {
  const rows = [];
  const structuredPages = [];
  const regular = [...pages.values()].filter(p => !isExtension(p));
  if (regular.length) {
    rows.push('## Pages');
    for (const p of regular) {
      const label = p.title ? `${p.title} (${p.url})` : p.url;
      rows.push(`${p.id}: ${label}${p.id === selected ? ' [selected]' : ''}`);
      structuredPages.push({ id: p.id, url: p.url, title: p.title, selected: p.id === selected });
    }
  }
  return { rows, structuredPages };
}

// result(): builds a tools/call result the way McpResponse.handle/format does.
function result({ lines = [], notes = [], includePages = false, isError = false, extra = {}, content = [] }) {
  const structured = {};
  const text = [];
  if (reconnectPending) {
    reconnectPending = false;
    structured.reconnected = true;
    text.push(RECONNECT_NOTE);
  }
  if (lines.length) {
    structured.message = lines.join('\n');
    text.push(...lines);
  }
  text.push(...notes);
  if (includePages) {
    const { rows, structuredPages } = pageRows();
    text.push(...rows);
    if (structuredPages.length) structured.pages = structuredPages;
  }
  Object.assign(structured, extra);
  const out = { content: [{ type: 'text', text: text.join('\n') }, ...content] };
  if (isError) out.isError = true;
  if (effective.experimentalStructuredContent) out.structuredContent = structured;
  return out;
}

const directive = (url, name) => {
  const m = new RegExp(`#.*fake-${name}(?:=([^#&]*))?`).exec(url ?? '');
  return m ? (m[1] === undefined ? true : decodeURIComponent(m[1])) : undefined;
};
const sleep = ms => new Promise(r => setTimeout(r, ms));

// --- tools -------------------------------------------------------------------------
const pageIdProp = { pageId: { type: 'number', description: 'Targets a specific page by ID.' } };
function pageTool(name, props = {}, required = []) {
  const routed = effective.pageIdRouting;
  return {
    name,
    description: `fake ${name}`,
    inputSchema: {
      type: 'object',
      properties: { ...(routed ? pageIdProp : {}), ...props },
      required: [...(routed ? ['pageId'] : []), ...required],
      additionalProperties: false,
      $schema: 'http://json-schema.org/draft-07/schema#',
    },
  };
}
function plainTool(name, props = {}, required = []) {
  return {
    name,
    description: `fake ${name}`,
    inputSchema: { type: 'object', properties: props, required, additionalProperties: false,
      $schema: 'http://json-schema.org/draft-07/schema#' },
  };
}
const TOOLS = [
  plainTool('list_pages'),
  plainTool('select_page', { pageId: { type: 'number' }, bringToFront: { type: 'boolean' } }, ['pageId']),
  plainTool('close_page', { pageId: { type: 'number' } }, ['pageId']),
  plainTool('new_page', { url: { type: 'string' }, background: { type: 'boolean' },
    isolatedContext: { type: 'string' }, timeout: { type: 'integer' } }, ['url']),
  pageTool('navigate_page', { type: { type: 'string' }, url: { type: 'string' } }),
  pageTool('click', { uid: { type: 'string' } }, ['uid']),
  pageTool('take_screenshot', { filePath: { type: 'string' }, format: { type: 'string' } }),
  pageTool('take_snapshot'),
  pageTool('screencast_start', { filePath: { type: 'string', description: 'Output file path (.mp4).' } }),
  pageTool('screencast_stop'),
];

function targetPage(args) {
  const id = effective.pageIdRouting ? args.pageId : selected;
  if (!(typeof id === 'number' && Number.isInteger(id))) {
    throw new Error('pageId is required');
  }
  const page = pages.get(id);
  if (!page) throw new Error(`No page found with ID ${id}`);
  return page;
}

// Synthetic, deliberately malformed or ambiguous creation receipts. Each keeps
// the created tab open; none of the candidate ids may become recordable.
function malformReceipt(r, variant, id) {
  const sc = r.structuredContent;
  const row = sc?.pages?.find(p => p.id === id);
  switch (variant) {
    case 'two-selected': sc.pages.find(p => p.id === 1).selected = true; break;
    case 'dup-ids': sc.pages.push({ ...sc.pages.find(p => p.id === 2) }); break;
    case 'dup-selected-id': sc.pages.push({ ...row }); break;
    case 'string-id': row.id = String(id); break;
    case 'float-id': row.id = id + 0.5; break;
    case 'negative-id': row.id = -id; break;
    case 'zero-id': row.id = 0; break;
    case 'truthy-selected': row.selected = 1; break;
    case 'row-null': sc.pages.push(null); break;
    case 'no-structured': delete r.structuredContent; break;
    case 'no-pages': delete sc.pages; break;
    case 'pages-object': sc.pages = { [id]: row }; break;
    case 'no-text': r.content = []; break;
    case 'unlisted-selected':
      sc.pages = sc.pages.filter(p => p.id !== id);
      r.content[0].text = r.content[0].text.split('\n').filter(l => !l.startsWith(`${id}: `)).join('\n');
      break;
    default: throw new Error(`unknown receipt variant ${variant}`);
  }
}

async function callTool(name, args, requestId, meta) {
  args = args ?? {};
  switch (name) {
    case 'list_pages':
      return result({ includePages: true });
    case 'select_page': {
      const p = pages.get(args.pageId);
      if (!p) return result({ lines: [`No page found with ID ${args.pageId}`], isError: true });
      selected = p.id;
      return result({ includePages: true });
    }
    case 'close_page': {
      if (!pages.has(args.pageId)) return result({ lines: [`No page found with ID ${args.pageId}`], isError: true });
      if (pages.size === 1) return result({ lines: [CLOSE_PAGE_ERROR], includePages: true });
      pages.delete(args.pageId);
      recorders.delete(args.pageId);
      if (selected === args.pageId) selected = pages.keys().next().value;
      return result({ includePages: true });
    }
    case 'new_page': {
      const url = args.url;
      if (typeof url === 'string' && url.startsWith('chrome-extension:')) {
        // validateUrl runs before any tab exists (tools/pages.js:123-127).
        return result({ lines: ['Navigating to chrome-extension: URLs is not allowed without --categoryExtensions.'], isError: true });
      }
      const id = nextPageId++;
      const title = directive(url, 'title');
      pages.set(id, { id, url, title: typeof title === 'string' ? title : '' });
      selected = id;
      log({ event: 'created', id, requestId });
      const delay = directive(url, 'delay');
      if (delay) await sleep(Number(delay));
      if (directive(url, 'exit')) process.exit(3);
      if (directive(url, 'stderr')) process.stderr.write('fake-peer diagnostic: hello from the child\n');
      if (directive(url, 'garbage')) await rawWrite('this line is not JSON-RPC\n');
      if (directive(url, 'truncated')) {
        await rawWrite('{"jsonrpc":"2.0","id":');
        process.exit(0);
      }
      if (directive(url, 'roots-during')) await askRoots(requestId);
      if (directive(url, 'reconnect')) reconnectPending = true;
      const fallback = directive(url, 'fallback');
      if (fallback) {
        // A foreign actor closed the created tab before the response snapshot.
        pages.delete(id);
        selected = pages.keys().next().value ?? null;
        const how = fallback === 'listed' ? 'is no longer listed' : 'was closed';
        const notes = [`${FALLBACK_PREFIX} ${how}.${selected !== null ? ` Page ${selected} is now selected.` : ''}`];
        const r = result({ includePages: true });
        r.content[0].text = notes.join('\n') + '\n' + r.content[0].text;
        return r;
      }
      if (directive(url, 'fail-open')) {
        // Navigation failed and the tab survived; adversarially it is still selected.
        return result({ lines: ['Navigation timeout of 1 ms exceeded'], includePages: true, isError: true });
      }
      const receipt = directive(url, 'receipt');
      const r = result({ includePages: true });
      if (receipt) malformReceipt(r, receipt, id);
      return r;
    }
    case 'navigate_page': {
      const p = targetPage(args);
      if (directive(args.url, 'reconnect')) {
        // Adversarial: ids survive the reconnect, so only the notice can clear grants.
        reconnectPending = true;
      }
      if (args.url) p.url = args.url;
      return result({ lines: [`Successfully navigated to ${args.url}.`], includePages: true });
    }
    case 'click': {
      const p = targetPage(args);
      if (args.uid === 'popup') {
        const id = nextPageId++;
        pages.set(id, { id, url: 'https://popup.example/opened-by-' + p.id, title: 'Popup' });
        log({ event: 'popup', id, requestId });
        return result({ lines: ['Successfully clicked on the element'], includePages: true,
          extra: { openedPages: [{ id, url: pages.get(id).url, title: 'Popup', selected: false }] } });
      }
      return result({ lines: ['Successfully clicked on the element'] });
    }
    case 'take_screenshot': {
      targetPage(args);
      if (meta && meta.progressToken !== undefined) {
        await send({ jsonrpc: '2.0', method: 'notifications/progress',
          params: { progressToken: meta.progressToken, progress: 1, total: 1 } });
      }
      if (typeof args.filePath === 'string') {
        return result({ lines: [`Saved screenshot to ${args.filePath}.`] });
      }
      const bytes = Number(process.env.FAKE_IMAGE_BYTES ?? 64);
      const data = Buffer.alloc(bytes, 0x5a).toString('base64');
      return result({ lines: ['Took a screenshot of the current page.'],
        content: [{ type: 'image', data, mimeType: 'image/png' }] });
    }
    case 'take_snapshot': {
      const p = targetPage(args);
      const bytes = Number(process.env.FAKE_SNAPSHOT_BYTES ?? 32);
      return result({ lines: [`## Snapshot of page ${p.id}`, 'x'.repeat(bytes)] });
    }
    case 'screencast_start': {
      const p = targetPage(args);
      if (recorders.has(p.id)) {
        return result({ lines: ['Error: a screencast recording is already in progress. Use screencast_stop to stop it before starting a new one.'] });
      }
      let file = args.filePath;
      if (file === undefined || file === '') {
        if (!insideWriteRoot(os.tmpdir())) {
          log({ event: 'write-refused', id: p.id, tmpdir: os.tmpdir() });
          return result({ lines: ['fake-peer: os.tmpdir() is outside FAKE_WRITE_ROOT; nothing written'], isError: true });
        }
        const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'chrome-devtools-mcp-'));
        file = path.join(dir, 'screencast.mp4');
        fs.writeFileSync(file, 'fake-mp4\n');
        log({ event: 'recording-file', id: p.id, file });
      } else {
        // Never touch a caller-supplied path; record the attempt only.
        log({ event: 'recording-file', id: p.id, file, explicit: true });
      }
      recorders.set(p.id, file);
      return result({ lines: [`Screencast recording started. The recording will be saved to ${file}. Use screencast_stop to stop recording.`] });
    }
    case 'screencast_stop': {
      const p = targetPage(args);
      const file = recorders.get(p.id);
      if (!file) return result({ lines: ['Error: no active screencast recording to stop.'] });
      recorders.delete(p.id);
      return result({ lines: [`The screencast recording has been stopped and saved to ${file}.`] });
    }
    default:
      return { content: [{ type: 'text', text: `Tool ${name} not found` }], isError: true };
  }
}

// --- framing -------------------------------------------------------------------------
const CHUNK = Number(process.env.FAKE_CHUNK ?? 0);
const COALESCE = process.env.FAKE_COALESCE === '1';
let writeChain = Promise.resolve();
function rawWrite(text) {
  writeChain = writeChain.then(async () => {
    const buf = Buffer.from(text, 'utf8');
    if (!CHUNK) {
      await new Promise(r => process.stdout.write(buf, r));
      return;
    }
    for (let i = 0; i < buf.length; i += CHUNK) {
      await new Promise(r => process.stdout.write(buf.subarray(i, i + CHUNK), r));
      await sleep(1);
    }
  });
  return writeChain;
}
function send(msg) {
  log({ dir: 'out', msg });
  return rawWrite(JSON.stringify(msg) + '\n');
}

let serverRequestId = 0;
const awaitingClient = new Map();
function askRoots(id) {
  // A server-originated request whose id may collide with a client request id.
  const reqId = id ?? serverRequestId++;
  const p = new Promise(r => awaitingClient.set(JSON.stringify(reqId), r));
  send({ jsonrpc: '2.0', id: reqId, method: 'roots/list' });
  return p;
}

const EXCLUSIVE = new Set(['list_pages', 'select_page', 'close_page', 'new_page', 'screencast_start', 'screencast_stop']);
let exclusiveChain = Promise.resolve();
let clientCaps = null;
async function onMessage(msg) {
  if (Array.isArray(msg) || msg === null || typeof msg !== 'object') return;
  if (msg.method === undefined && 'id' in msg) {
    const key = JSON.stringify(msg.id);
    const waiter = awaitingClient.get(key);
    if (waiter) {
      awaitingClient.delete(key);
      waiter(msg);
    }
    return;
  }
  if (!('id' in msg)) {
    if (msg.method === 'notifications/initialized' && clientCaps && clientCaps.roots) {
      askRoots();
    }
    if (msg.method === 'notifications/roots/list_changed') askRoots();
    return;
  }
  const id = msg.id;
  try {
    switch (msg.method) {
      case 'initialize': {
        clientCaps = msg.params?.capabilities ?? {};
        const requested = msg.params?.protocolVersion;
        await send({ jsonrpc: '2.0', id, result: {
          protocolVersion: process.env.FAKE_PROTOCOL ?? (SUPPORTED.includes(requested) ? requested : SUPPORTED[0]),
          capabilities: { logging: {}, tools: { listChanged: true } },
          serverInfo: { name: process.env.FAKE_NAME ?? 'chrome_devtools', title: 'Chrome DevTools MCP server',
            version: process.env.FAKE_VERSION ?? '1.14.0' },
        } });
        return;
      }
      case 'ping':
        await send({ jsonrpc: '2.0', id, result: {} });
        return;
      case 'tools/list':
        await send({ jsonrpc: '2.0', id, result: { tools: TOOLS } });
        return;
      case 'tools/call': {
        const name = msg.params?.name;
        let r;
        const run = async () => {
          const fakeDelay = msg.params?._meta?.fakeDelayMs;
          if (typeof fakeDelay === 'number') await sleep(fakeDelay);
          try {
            return await callTool(name, msg.params?.arguments, id, msg.params?._meta);
          } catch (err) {
            return result({ lines: [String(err.message)], isError: true });
          }
        };
        if (EXCLUSIVE.has(name)) {
          // Exclusive tools run one at a time, in arrival order, as in the real server.
          const turn = exclusiveChain.then(run);
          exclusiveChain = turn.catch(() => {});
          r = await turn;
        } else {
          r = await run();
        }
        if (COALESCE) {
          const note = { jsonrpc: '2.0', method: 'notifications/message', params: { level: 'info', data: 'coalesced' } };
          const resp = { jsonrpc: '2.0', id, result: r };
          log({ dir: 'out', msg: note });
          log({ dir: 'out', msg: resp });
          await rawWrite(JSON.stringify(note) + '\n' + JSON.stringify(resp) + '\n');
          return;
        }
        await send({ jsonrpc: '2.0', id, result: r });
        return;
      }
      default:
        await send({ jsonrpc: '2.0', id, error: { code: -32601, message: 'Method not found' } });
    }
  } catch (err) {
    process.stderr.write(`fake-peer: ${err.stack}\n`);
  }
}

let pending = Buffer.alloc(0);
const decoder = new TextDecoder('utf-8', { fatal: true });
process.stdin.on('data', chunk => {
  pending = Buffer.concat([pending, chunk]);
  let nl;
  while ((nl = pending.indexOf(0x0a)) !== -1) {
    const line = pending.subarray(0, nl);
    pending = pending.subarray(nl + 1);
    let msg;
    try {
      msg = JSON.parse(decoder.decode(line));
    } catch {
      log({ dir: 'in-invalid', raw: line.toString('base64') });
      continue;
    }
    log({ dir: 'in', msg });
    void onMessage(msg);
  }
});
process.stdin.on('end', () => {
  log({ event: 'stdin-end' });
  writeChain.then(() => process.exit(0));
});
