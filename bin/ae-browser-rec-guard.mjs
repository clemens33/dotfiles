import {spawn} from 'node:child_process';
import {setTimeout as delay} from 'node:timers/promises';

// The pinned SDK reads up to 10 MiB. Private structuredContent can duplicate
// public result text, so the child needs a larger limit than the client.
const CLIENT_FRAME_BYTES = 16 * 1024 * 1024;
const CHILD_FRAME_BYTES = 32 * 1024 * 1024;
const MAX_PENDING = 1024;
const MAX_CANCELLED = 65536;
const MAX_CANCELLED_ID_BYTES = 4 * 1024 * 1024;
const MAX_ID_LENGTH = 1024;
const PROTOCOLS = new Set(['2024-10-07', '2024-11-05', '2025-03-26', '2025-06-18', '2025-11-25']);
const FALLBACK_NOTE = 'Note: the previously selected page ';
const RECONNECT_NOTE = 'Note: the browser was restarted or reconnected since the last call.';
const LAST_TAB_NOTE = 'The last open page cannot be closed. It is fine to keep it open.';

function isObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function isRequestId(value) {
  return Number.isSafeInteger(value) || (typeof value === 'string' && value.length <= MAX_ID_LENGTH);
}

function isPageId(value) {
  return Number.isSafeInteger(value) && value > 0;
}

function hasOnlyKeys(object, keys) {
  return Object.keys(object).every(key => keys.includes(key));
}

function envelopeKind(message) {
  if (!isObject(message) || message.jsonrpc !== '2.0') {
    throw new Error('expected a single JSON-RPC 2.0 object');
  }
  const hasId = Object.hasOwn(message, 'id');
  if (hasId && !isRequestId(message.id)) throw new Error('invalid JSON-RPC ID');

  if (Object.hasOwn(message, 'method')) {
    if (typeof message.method !== 'string' || !message.method ||
        !hasOnlyKeys(message, ['jsonrpc', 'id', 'method', 'params']) ||
        (Object.hasOwn(message, 'params') && !isObject(message.params))) {
      throw new Error('invalid JSON-RPC request or notification');
    }
    return hasId ? 'request' : 'notification';
  }

  const hasResult = Object.hasOwn(message, 'result');
  const hasError = Object.hasOwn(message, 'error');
  if (!hasId || hasResult === hasError || !hasOnlyKeys(message, ['jsonrpc', 'id', 'result', 'error']) ||
      (hasResult && !isObject(message.result)) ||
      (hasError && (!isObject(message.error) || !Number.isSafeInteger(message.error.code) ||
        typeof message.error.message !== 'string'))) {
    throw new Error('invalid JSON-RPC response');
  }
  return 'response';
}

async function* readFrames(stream, limit) {
  const decoder = new TextDecoder('utf-8', {fatal: true, ignoreBOM: true});
  let buffer = Buffer.alloc(0);
  let used = 0;
  for await (const chunk of stream) {
    for (let start = 0; start < chunk.length;) {
      const newline = chunk.indexOf(0x0a, start);
      let line = chunk.subarray(start, newline === -1 ? chunk.length : newline);
      const size = used + line.length;
      if (size > limit) throw new Error(`frame exceeds ${limit} bytes`);
      if (used || newline === -1) {
        if (size > buffer.length) {
          const next = Buffer.allocUnsafe(Math.min(limit, Math.max(size, buffer.length * 2)));
          buffer.copy(next, 0, 0, used);
          buffer = next;
        }
        line.copy(buffer, used);
        used = size;
        if (newline === -1) break;
        line = buffer.subarray(0, used);
        buffer = Buffer.alloc(0);
        used = 0;
      }
      let message;
      try {
        message = JSON.parse(decoder.decode(line));
      } catch {
        throw new Error('invalid UTF-8 or JSON frame');
      }
      yield message;
      start = newline + 1;
    }
  }
  if (used) throw new Error('unterminated frame');
}

function writeFrame(stream, message, limit) {
  // Canonicalize inspected messages so no duplicate-key interpretation can
  // differ between the proxy and the recipient.
  const line = JSON.stringify(message);
  if (Buffer.byteLength(line) > limit) throw new Error(`output frame exceeds ${limit} bytes`);
  return new Promise((resolve, reject) => {
    stream.write(`${line}\n`, error => error ? reject(error) : resolve());
  });
}

function toolError(id, text) {
  return {jsonrpc: '2.0', id, result: {isError: true, content: [{type: 'text', text}]}};
}

function textBlock(block) {
  return isObject(block) && block.type === 'text' && typeof block.text === 'string';
}

function creationText(result) {
  if (Array.isArray(result?.content) && result.content.length === 1 && textBlock(result.content[0])) {
    return result.content[0].text;
  }
}

// Only these two fields of the pinned McpResponse.pages rows carry authority.
function pageReceipt(structured) {
  if (!isObject(structured) || !Array.isArray(structured.pages)) return;
  const ids = new Set();
  let selected;
  for (const row of structured.pages) {
    if (!isObject(row) || !isPageId(row.id) || typeof row.selected !== 'boolean' || ids.has(row.id)) return;
    ids.add(row.id);
    if (row.selected) {
      if (selected !== undefined) return;
      selected = row.id;
    }
  }
  if (selected !== undefined) return {ids, selected};
}

function requestPeer() {
  return {pending: new Map(), cancelled: new Set(), cancelledIdBytes: 0, reportedUnmatchedReply: false};
}

const clientPeer = requestPeer();
const childPeer = requestPeer();
const owned = new Set();
let ownershipGeneration = 0;
let handshake = 'disabled';
let initialization;

function clearOwnership() {
  owned.clear();
  ownershipGeneration++;
}

function observeReconnect(result) {
  const structured = result?.structuredContent;
  const reconnected = (isObject(structured) && Object.hasOwn(structured, 'reconnected') &&
    structured.reconnected !== false) || (Array.isArray(result?.content) &&
      result.content.some(block => textBlock(block) && block.text.includes(RECONNECT_NOTE)));
  if (reconnected) clearOwnership();
}

function inspectToolResult(request, result) {
  observeReconnect(result);
  const structured = result?.structuredContent;
  if (result) delete result.structuredContent;
  if (request.generation !== ownershipGeneration) return;
  if (request.tool !== 'new_page' && request.tool !== 'close_page') return;

  const text = creationText(result);
  const ok = result && (result.isError === undefined || result.isError === false) &&
    typeof text === 'string' && !text.includes(FALLBACK_NOTE);
  const pages = ok ? pageReceipt(structured) : undefined;
  if (request.tool === 'new_page') {
    if (pages && !Object.hasOwn(structured, 'errorMessage')) owned.add(pages.selected);
  } else if (request.pageId !== undefined) {
    const lastTab = pages?.ids.has(request.pageId) &&
      (text === LAST_TAB_NOTE || text.startsWith(`${LAST_TAB_NOTE}\n`));
    if (!lastTab) owned.delete(request.pageId);
  }
}

function recordingRefusal(args) {
  if (isObject(args) && Object.hasOwn(args, 'filePath')) {
    return 'Omit filePath. The recording server allocates a private output path.';
  }
  if (!isObject(args) || Object.keys(args).length !== 1 || !isPageId(args.pageId)) {
    return 'Pass only the explicit positive integer pageId in the recording arguments.';
  }
  if (handshake !== 'ready') {
    return 'Recording requires a supported Chrome DevTools MCP 1.14.0 handshake.';
  }
  if (!owned.has(args.pageId)) {
    return 'Recording requires a pageId from a successful new_page call in this recording seat.';
  }
}

function idBytes(id) {
  return typeof id === 'string' ? id.length * 2 : 0;
}

function cancelRequest(peer, id) {
  const request = peer.pending.get(id);
  if (!request) return;
  const bytes = idBytes(id);
  // A cancelled SDK request usually has no reply. Reserve its ID separately
  // from live requests so a late reply can never answer a different request.
  if (peer.cancelled.size >= MAX_CANCELLED || peer.cancelledIdBytes + bytes > MAX_CANCELLED_ID_BYTES) {
    throw new Error('too many unanswered cancelled request IDs');
  }
  peer.pending.delete(id);
  peer.cancelled.add(id);
  peer.cancelledIdBytes += bytes;
  if (request === initialization) initialization = undefined;
  if (request.tool === 'close_page' && request.generation === ownershipGeneration) {
    owned.delete(request.pageId);
  }
}

// Requests and responses from the two peers occupy separate ID namespaces.
// An object return value replies locally, null drops a message, and undefined forwards it.
function inspect(message, fromClient) {
  const outward = fromClient ? clientPeer : childPeer;
  const inward = fromClient ? childPeer : clientPeer;
  const kind = envelopeKind(message);
  if (kind === 'response') {
    const request = inward.pending.get(message.id);
    if (!request) {
      if (inward.cancelled.delete(message.id)) inward.cancelledIdBytes -= idBytes(message.id);
      if (!fromClient) observeReconnect(message.result);
      if (!inward.reportedUnmatchedReply) {
        console.error(`ae-browser-rec-guard: dropped an unmatched or cancelled ${fromClient ? 'client' : 'child'} reply`);
        inward.reportedUnmatchedReply = true;
      }
      return null;
    }
    inward.pending.delete(message.id);
    if (request === initialization) {
      const result = message.result;
      initialization = undefined;
      if (request.validInitialize && PROTOCOLS.has(result?.protocolVersion) &&
          result.serverInfo?.name === 'chrome_devtools' && result.serverInfo?.version === '1.14.0' &&
          isObject(result.capabilities?.tools)) {
        handshake = 'negotiated';
      }
    }
    if (!fromClient && request.toolCall) inspectToolResult(request, message.result);
    return;
  }

  const {id, method, params} = message;
  if (kind === 'notification') {
    if (method === 'tools/call' || method === 'initialize') throw new Error(`${method} requires an ID`);
    if (fromClient && method === 'notifications/initialized' && handshake === 'negotiated') {
      handshake = 'ready';
    }
    if (method === 'notifications/cancelled') cancelRequest(outward, params?.requestId);
    return;
  }

  if (outward.pending.has(id)) throw new Error('duplicate in-flight request ID');
  if (outward.cancelled.has(id)) {
    return {jsonrpc: '2.0', id, error: {code: -32600, message: 'Request ID is reserved by a cancelled request.'}};
  }
  if (outward.pending.size >= MAX_PENDING) throw new Error('too many in-flight requests');
  const request = {};
  if (fromClient && method === 'initialize') {
    clearOwnership();
    handshake = 'disabled';
    initialization = request;
    request.validInitialize = typeof params?.protocolVersion === 'string' && isObject(params.capabilities) &&
      typeof params.clientInfo?.name === 'string' && typeof params.clientInfo?.version === 'string';
  }
  if (method === 'tools/call') {
    const name = params?.name;
    const args = params?.arguments;
    if (typeof name !== 'string' || !name) throw new Error('tools/call requires a tool name');
    if (fromClient && (name === 'screencast_start' || name === 'screencast_stop')) {
      const refusal = recordingRefusal(args);
      if (refusal) return toolError(id, refusal);
      message.params = {name, arguments: {pageId: args.pageId}};
      if (isObject(params._meta)) message.params._meta = params._meta;
    } else if (args !== undefined && !isObject(args)) {
      throw new Error('tools/call arguments must be an object');
    }
    request.toolCall = true;
    if (fromClient && handshake === 'ready' && (name === 'new_page' || name === 'close_page')) {
      request.tool = name;
      request.generation = ownershipGeneration;
      if (name === 'close_page' && isPageId(args?.pageId)) request.pageId = args.pageId;
    }
  }
  outward.pending.set(id, request);
}

async function settlesWithin(promise, ms) {
  let timer;
  try {
    return await Promise.race([promise.then(() => true), new Promise(resolve => {
      timer = setTimeout(resolve, ms, false);
    })]);
  } finally {
    clearTimeout(timer);
  }
}

async function run() {
  const {stdin, stdout} = process;
  const child = spawn('npx', process.argv.slice(2), {
    detached: true,
    stdio: ['pipe', 'pipe', 'inherit'],
    env: {...process.env, CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY: '1'},
  });
  const closed = new Promise(resolve => child.once('close', resolve));
  let stop;
  const shutdown = new Promise(resolve => { stop = resolve; });
  let ending = false;
  let clientEnded = false;

  function end(reason, code = 1) {
    if (reason && !process.exitCode) {
      console.error(`ae-browser-rec-guard: ${reason}`);
      process.exitCode = code;
    }
    if (ending) return;
    ending = true;
    handshake = 'disabled';
    clearOwnership();
    stdin.destroy();
    child.stdin.end();
    stop();
  }

  child.on('error', error => end(`could not start the recording server: ${error.message}`));
  child.on('exit', (code, signal) => {
    if (!clientEnded || code !== 0) end(`recording server exited (${signal ?? code})`);
  });
  child.stdin.on('error', error => { if (!ending) end(`child input: ${error.message}`); });
  stdout.on('error', error => end(`client output: ${error.message}`));
  process.on('SIGINT', () => end('received SIGINT', 130));
  process.on('SIGTERM', () => end('received SIGTERM', 143));

  async function forwardClient() {
    try {
      for await (const message of readFrames(stdin, CLIENT_FRAME_BYTES)) {
        if (ending) break;
        // An idless tool call cannot get a correlated reply. Drop it locally.
        if (message?.jsonrpc === '2.0' && message.method === 'tools/call' &&
            (message.id === undefined || message.id === null)) continue;
        const reply = inspect(message, true);
        if (reply === null) continue;
        if (reply) await writeFrame(stdout, reply, CHILD_FRAME_BYTES);
        else await writeFrame(child.stdin, message, CLIENT_FRAME_BYTES);
      }
      clientEnded = true;
      end();
    } catch (error) {
      if (!ending) end(`client transport: ${error.message}`);
    }
  }

  async function forwardChild() {
    try {
      for await (const message of readFrames(child.stdout, CHILD_FRAME_BYTES)) {
        if (process.exitCode) break;
        const reply = inspect(message, false);
        if (reply === null) continue;
        if (reply) await writeFrame(child.stdin, reply, CLIENT_FRAME_BYTES);
        else await writeFrame(stdout, message, CHILD_FRAME_BYTES);
      }
      if (!ending) end('recording server closed its output');
    } catch (error) {
      end(`child transport: ${error.message}`);
    }
  }

  function signalGroup(signal) {
    if (!child.pid) return false;
    try {
      process.kill(-child.pid, signal);
      return true;
    } catch (error) {
      if (error.code !== 'ESRCH') throw error;
      return false;
    }
  }

  const drained = Promise.all([forwardClient(), forwardChild(), closed]);
  async function stoppedWithin(ms) {
    const deadline = Date.now() + ms;
    if (!await settlesWithin(drained, ms)) return false;
    while (Date.now() < deadline && signalGroup(0)) await delay(50);
    return !signalGroup(0);
  }

  await shutdown;
  if (!await stoppedWithin(1500)) {
    signalGroup('SIGTERM');
    if (!await stoppedWithin(1500)) {
      signalGroup('SIGKILL');
      child.stdout.destroy();
      if (!await settlesWithin(drained, 1500)) stdout.destroy();
      await closed;
    }
  }
}

await run();
