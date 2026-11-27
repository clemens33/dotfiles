# Frozen acceptance suite: chrome-devtools recording guard

Author: `rguard-rev` (Anthropic, opus55h). Test review: `rguard` (OpenAI, astra62md), verdict in `.local/rguard/tests-rev.md`.
Oracle: the approved design `.local/rguard/design.md` (sha256 887da334…), the lead rulings in `.local/briefs/brief-rguard-build.md`, and the chrome-devtools-mcp 1.14.0 package source. `fake-peer.mjs` cites the source lines it models. No expectation comes from the guard under test.

## Files and install mapping

Install the files byte-identically. Verify every sha256 against the frozen list that `rguard-rev` sent.

| Frozen source (`.local/rguard/acceptance/`) | Installed path |
|---|---|
| `test-browser-rec-guard.sh` | `tests/test-browser-rec-guard.sh` (mode 755) |
| `browser-rec-guard/acceptance.mjs` | `tests/browser-rec-guard/acceptance.mjs` |
| `browser-rec-guard/fake-peer.mjs` | `tests/browser-rec-guard/fake-peer.mjs` |
| `browser-rec-guard/README.md` | `tests/browser-rec-guard/README.md` |

Run the suite with `sh tests/test-browser-rec-guard.sh`. It needs Node 20 or later. Without `node` on PATH it prints SKIP and reports that 0 cases ran. A required gate sets `REC_GUARD_REQUIRE_NODE=1`, so a missing Node fails. A run in which no case matches fails. `REC_GUARD_ROOT=<repo>` tests another checkout. `REC_GUARD_ACC_ONLY=<name prefix>` runs a subset. `REC_GUARD_ACC_VERBOSE=1` prints guard stderr and the last peer log entries. A full run takes about 25 s.

## Frozen interface

1. The call chain is the literal `chrome-devtools` entry of `claude/browser-mcp-rec.json` (command, args, env). It runs under a temp HOME whose `~/.local/bin` holds symlinks `ae-browser-rec` → `<repo>/bin/ae-browser-rec` and `ae-browser-rec-guard.mjs` → `<repo>/bin/ae-browser-rec-guard.mjs`. The suite spawns the launcher directly, so the launcher's parent is the test process. The launch dir is `~/.local/share/ae/recordings/<stamp>-local-standalone-<test pid>`, because the suite removes AE_HOME, AE_SESSION and TMUX_PANE.
2. The guard starts its child as `npx` resolved through PATH. A fake `npx` comes first on PATH. The child inherits the guard's environment, plus the following changes.
3. The child argv is `-y chrome-devtools-mcp@1.14.0`, followed by exactly this set, in any order: `--browser-url=<AE_BROWSER_REC_TEST_URL>`, `--no-usage-statistics`, `--no-performance-crux`, `--screencast-fps=4`, `--filesystem-root=<launch dir>`, `--page-id-routing`, `--experimental-structured-content`, `--no-experimental-screencast`.
4. The child environment has `TMPDIR` set to the launch dir (os.tmpdir() resolves to it) and `CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY=1`. The child umask is 077.
5. The guard refuses a call locally with a JSON-RPC result that keeps the original request id and has `isError: true`. The result has a non-empty text content and no `structuredContent`. A refusal for a supplied `filePath` names `filePath` in its text.
6. The guard stdout carries only newline-delimited JSON-RPC 2.0 objects. Child stderr goes to guard stderr.
7. Every process under test runs in a throwaway nested cwd inside the suite's temp tree. The fake never writes to a path that a caller supplies. It writes a generated recording only when os.tmpdir() resolves inside that temp tree. A failing guard therefore cannot write into the checkout or its parent directories.
8. Every forwarded `tools/call` result equals the server's result with `structuredContent` removed. The comparison ignores key order. `initialize`, `tools/list`, protocol errors, notifications, `_meta` and roots requests and replies pass unchanged, in both directions.

## Frame bounds

Agreed with `rguard-drv`. The guard carries any frame up to the B9 sizes. From the child that is about 19 MiB, because structured output repeats the text in `structuredContent.message`. A guard needs a child-side bound of at least 20 MiB (32 MiB recommended) and a client-side bound of at least 10 MiB (16 MiB recommended). The guard never forwards a frame above 64 MiB in either direction (B11, B12). It may refuse the request or end the transport.

## Fake server model

`new_page`, `select_page`, `close_page`, `list_pages` and the two screencast tools run one at a time in arrival order, as `exclusive` tools do in 1.14.0. The other page tools run concurrently. The attribution rule in the design depends on that serialization.

## Cases (46)

- **A1:** the launcher-to-guard-to-child contract (interface items 2–4). It also proves that :9222 is not used.
- **B1–B10:** transparency.
  - B1–B3: initialize, tools/list and 8 tool calls, including an unknown tool.
  - B4: roots both ways and an ordinary `filePath` argument.
  - B5–B6: protocol errors, progress, `_meta` and coalesced notifications.
  - B7: stderr.
  - B8: split and coalesced frames and split UTF-8, in both directions.
  - B9: a 9 MiB text result and a 1,999,999-byte inline image. Stock screenshots of 2,000,000 bytes or more go to a file (`tools/screenshot.js:285-286`). The SDK ReadBuffer caps a frame at 10 MiB. With structured output on, the server repeats the text in `structuredContent.message`, so a child frame is about twice the size the client sees. A 16 MiB child-side bound fails B9.
  - B10: a server request id that equals a client request id still in flight.
  - B10b: string id `"7"` and numeric id `7` outstanding together, with replies reversed. Also a creation under `"8"` beside a foreign `select_page` under `8`. Correlation must use the exact type.
  - B11, B12: a frame above 64 MiB from the child or from the client is never forwarded.
- **C1–C17:** grants.
  - C1: own page start and stop, with exactly `{pageId}`. The files are mode 0600 in a 0700 temp dir inside the launch dir, and each recording gets its own file.
  - C2: foreign tabs.
  - C3: select and navigate of a foreign tab.
  - C4: navigating an own tab.
  - C5: popup.
  - C6: fallback note, in both stock wordings ("was closed", "is no longer listed").
  - C7: a failed navigation that leaves its tab open (ruling N3).
  - C8: a `chrome-extension://` new_page fails before a tab exists, as in stock (`utils/url.js:302-305`). Nothing is granted (ruling N6).
  - C8b: 14 synthetic malformed or ambiguous receipts grant none of their candidate ids: two selected rows, duplicate ids, a duplicate selected id, a string, fractional, negative or zero id, a truthy non-boolean `selected`, a null row, no structured content, no pages, pages as an object, no text block, and a created tab missing from the list.
  - C9: a hostile title that injects a row (ruling N2).
  - C10: a page-generated fake fallback warning (ruling N2).
  - C11: cancellation.
  - C12: close revokes the grant.
  - C13: the stock last-tab refusal keeps the grant.
  - C14: a reconnect notice, including one on the creating reply.
  - C15: restart.
  - C16: concurrent guards.
  - C17: a start that guesses the id of a pending new_page.
- **D1–D9:** argument and envelope validation.
  - D1: any `filePath`, including an empty or null one. No recording starts, and the fake writes nothing.
  - D2: malformed ids.
  - D3: extra arguments.
  - D4: duplicate JSON keys.
  - D5: notification and null-id calls.
  - D6: batch.
  - D7: a duplicate id still in flight, which a replace-on-duplicate guard would use to grant a foreign tab. The duplicate never reaches the server.
  - D8: a call before initialize.
  - D9: invalid client frames.
- **E1–E3:** configuration and handshake.
  - E1: config files in HOME, XDG_CONFIG_HOME and PLUGIN_DATA, including `watchConfig` (ruling N2, the reload attempt).
  - E2: a server identity other than `chrome_devtools` 1.14.0 disables recording but not browsing.
  - E3: protocol 2025-06-18.
  - E4: when the server negotiates an unsupported protocol version, no recording call reaches it. The transport may end.
- **F1–F3:** lifecycle.
  - F1: stdin EOF ends the guard and its child.
  - F2: a child exit ends the guard with a nonzero status while stdin stays open.
  - F3: corrupt child stdout ends the transport and is never forwarded.
  - F4: an unterminated final child line is never forwarded. Each session also requires empty residual stdout after the stdout close event.

Some cases accept more than one guard behaviour where the design allows it. For a batch, an invalid frame, duplicate JSON keys, a duplicate id, an oversized frame, an unknown protocol or a call before initialize, the guard may reply, drop the frame or end the transport. In each of these cases the frame must never be forwarded and must never record.

## Change to `tests/test-browser-mcp.sh` section 13

The existing section 13 asserts the old child argv and breaks when the guard lands. Replace its expected argv set with interface item 3. Add `--browser-url=http://127.0.0.1:9222` as that section does. Add the env check `CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY=1`, and keep the TMPDIR and umask checks. Its fake `npx` exits at once while stdin stays open, and F2 requires the guard to exit then. Add a check that the installer links `~/.local/bin/ae-browser-rec-guard.mjs` to `bin/ae-browser-rec-guard.mjs`. `just test` already runs `tests/test-browser-rec-guard.sh` through its `tests/test-*.sh` glob. `rguard-rev` reviews this change.

## Disputes

The implementer never edits these files. A disputed case goes back to `rguard-rev` with evidence: the case name, the observed behaviour and a design or source citation. A changed file gets a new hash and a new test review.
