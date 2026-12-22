#!/bin/sh
# Contract for the on-demand browser MCP servers (Clemens 2026-11-09).
#
# Requirement: no harness starts a browser MCP server (chrome-devtools,
# playwright) by default; a seat opts in per launch. The invariant is that a
# default session spawns none and an opted-in seat gets the pinned definition.
#
# Expected outcomes come from the frozen oracle in the brief and the pre-change
# chrome-devtools object, written out literally below. They are never read from
# the files under test. Everything runs in a throwaway HOME: no real home, no
# browser, no MCP server process is started.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
PY=${PYTHON:-python3}
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-browser-mcp.XXXXXX")
HOME_DIR=$TMP_ROOT/home

cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT HUP INT TERM

PASS=0
FAIL=0

ok() {
    printf 'PASS: %s\n' "$1"
    PASS=$((PASS + 1))
}

bad() {
    printf 'FAIL: %s\n' "$1" >&2
    FAIL=$((FAIL + 1))
}

check() { # check <description> <command...>
    desc=$1
    shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

jq_true() { # jq_true <file> <filter...>
    jt_file=$1
    shift
    jq -e "$@" "$jt_file" >/dev/null
}

# The pre-change definition of chrome-devtools, byte for byte as a value.
CD_DEF='{"type":"stdio","command":"npx","args":["-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9222","--no-usage-statistics","--no-performance-crux"],"env":{}}'
PW_DEF='{"command":"ae-browser-rec","args":["playwright-base"],"env":{"DISPLAY":""}}'
# Three browsers (2026-12-06): the signed-in watch browser's server runs behind the focus guard, the
# headless one beside it on :9223 runs behind the same command, which only starts its browser on demand
# (2026-12-07). codex stays on the pre-change definition until its entry is decided.
CD_GUARDED='{"type":"stdio","command":"ae-browser-watch-guard","args":["npx","-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9222","--no-usage-statistics","--no-performance-crux"],"env":{}}'
CD_HEADLESS='{"type":"stdio","command":"ae-browser-watch-guard","args":["npx","-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9223","--no-usage-statistics","--no-performance-crux"],"env":{}}'
# The same pins as command arrays (opencode shape).
CD_CMD='["ae-browser-watch-guard","npx","-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9222","--no-usage-statistics","--no-performance-crux"]'
CD_HEADLESS_CMD='["ae-browser-watch-guard","npx","-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9223","--no-usage-statistics","--no-performance-crux"]'
CD_ARGS='["-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9222","--no-usage-statistics","--no-performance-crux"]'

SOURCE=$ROOT/claude/mcpServers.json
OPTIN=$ROOT/claude/browser-mcp.json
SETTINGS=$ROOT/claude/settings.json

# --- 1. the default Claude/Muse/Copilot source is empty ---------------------------

check 'claude/mcpServers.json is {}' jq_true "$SOURCE" '. == {}'

# --- 2-4. the opt-in file ----------------------------------------------------------

check 'claude/browser-mcp.json is JSON with only the mcpServers key' \
    jq_true "$OPTIN" 'keys == ["mcpServers"]'
check 'claude/browser-mcp.json holds exactly chrome-devtools, chrome-devtools-headless and playwright' \
    jq_true "$OPTIN" '.mcpServers | keys == ["chrome-devtools", "chrome-devtools-headless", "playwright"]'
check 'chrome-devtools in the opt-in file is the pinned server behind the watch guard on :9222' \
    jq_true "$OPTIN" --argjson want "$CD_GUARDED" '.mcpServers["chrome-devtools"] == $want'
check 'chrome-devtools-headless in the opt-in file is the pinned server on :9223 behind the on-demand start' \
    jq_true "$OPTIN" --argjson want "$CD_HEADLESS" '.mcpServers["chrome-devtools-headless"] == $want'
check 'base playwright selects the non-recording launcher mode with DISPLAY empty' \
    jq_true "$OPTIN" --argjson want "$PW_DEF" '.mcpServers.playwright == $want'
no_latest() {
    ! grep -Fq '@latest' "$OPTIN"
}
check 'the opt-in file never uses @latest' no_latest

# --- 4b. chrome-debug has one launcher behind it --------------------------------

# What the launcher starts is the contract of tests/test-chrome-automation.sh
# (headless on macOS, sign-in without a debug port). Here: chrome-debug and the
# installed command are that launcher, and chrome-debug starts nothing itself.
chrome_debug_delegates() {
    cdb_body=$(grep -Ev '^[[:space:]]*#' "$ROOT/fish/functions/chrome-debug.fish")
    printf '%s\n' "$cdb_body" | grep -Eq '^[[:space:]]*command chrome-automation \$argv$' || return 1
    ! printf '%s\n' "$cdb_body" | grep -Eq '^[[:space:]]*(open|google-chrome)[[:space:]]'
}
check 'chrome-debug delegates to chrome-automation and launches nothing itself' chrome_debug_delegates
check 'install links bin/chrome-automation to ~/.local/bin' \
    grep -Eq '^[[:space:]]*~/\.local/bin/chrome-automation: bin/chrome-automation$' "$ROOT/install.conf.yaml"
check 'bin/chrome-automation is executable' test -x "$ROOT/bin/chrome-automation"

# --- 5. playwright is off by default for every Claude home -----------------------

check 'claude/settings.json disables the .mcp.json playwright server' \
    jq_true "$SETTINGS" '(.disabledMcpjsonServers // []) | index("playwright") != null'
mkdir -p "$HOME_DIR/.claude-p" "$HOME_DIR/.claude-m" "$HOME_DIR/.claude-mic"
HOME=$HOME_DIR sh "$ROOT/scripts/render-claude-settings.sh" >/dev/null 2>&1 || true
check 'rendered claude-p settings keep disabledMcpjsonServers' \
    jq_true "$HOME_DIR/.claude-p/settings.json" '(.disabledMcpjsonServers // []) | index("playwright") != null'
check 'rendered claude-m settings keep disabledMcpjsonServers' \
    jq_true "$HOME_DIR/.claude-m/settings.json" '(.disabledMcpjsonServers // []) | index("playwright") != null'
check 'rendered claude-mic settings keep disabledMcpjsonServers' \
    jq_true "$HOME_DIR/.claude-mic/settings.json" '(.disabledMcpjsonServers // []) | index("playwright") != null'

# --- 6-8. install proof in a throwaway HOME ---------------------------------------
# A target that already has chrome-devtools next to a machine-local server, merged
# with the TRACKED source, loses chrome-devtools and keeps the local server.

CLAUDE_T=$TMP_ROOT/claude/.claude.json
mkdir -p "$(dirname "$CLAUDE_T")"
printf '%s\n' '{"runtime":"keep","mcpServers":{"chrome-devtools":{"command":"old"},"machine-local":{"command":"local"}}}' >"$CLAUDE_T"
HOME=$HOME_DIR bash "$ROOT/scripts/mcp-merge.sh" "$CLAUDE_T" "$SOURCE" >/dev/null 2>&1 || true
check 'mcp-merge with the tracked source removes chrome-devtools and keeps the local server' \
    jq_true "$CLAUDE_T" '.runtime == "keep" and (.mcpServers | has("chrome-devtools") | not) and .mcpServers["machine-local"].command == "local"'

for spelling in mcpServers mcp_servers; do
    muse_t=$TMP_ROOT/muse-$spelling/settings.json
    mkdir -p "$(dirname "$muse_t")"
    jq -n --arg key "$spelling" '{runtime_nonce:"keep",($key):{"chrome-devtools":{command:"old"},"machine-local":{command:"local"}}}' >"$muse_t"
    HOME=$HOME_DIR sh "$ROOT/scripts/muse-settings-merge.sh" "$muse_t" "$ROOT/muse/settings.json" "$SOURCE" >/dev/null 2>&1 || true
    check "muse-settings-merge with the tracked source removes chrome-devtools ($spelling)" \
        jq_true "$muse_t" '.runtime_nonce == "keep" and (has("mcp_servers") | not) and (.mcpServers | has("chrome-devtools") | not) and .mcpServers["machine-local"].command == "local"'
done

COP_T=$TMP_ROOT/copilot/mcp-config.json
mkdir -p "$(dirname "$COP_T")"
printf '%s\n' '{"mcpServers":{"local":{"custom":true},"chrome-devtools":{"type":"local","command":"npx","args":[],"env":{},"tools":["*"]}}}' >"$COP_T"
HOME=$HOME_DIR sh -c 'bash "$1" "$2" "$3"' _ "$ROOT/scripts/copilot-mcp-merge.sh" "$COP_T" "$SOURCE" >/dev/null 2>&1 || true
check 'copilot merge with the tracked source deletes chrome-devtools and keeps the local server' \
    jq_true "$COP_T" '.mcpServers == {"local": {"custom": true}}'
COP_SRC=$TMP_ROOT/copilot-source.json
printf '%s\n' "{\"chrome-devtools\":$CD_DEF}" >"$COP_SRC"
cp "$COP_T" "$TMP_ROOT/copilot-before.json"
cop_rejects_chrome() {
    if bash "$ROOT/scripts/copilot-mcp-merge.sh" "$COP_T" "$COP_SRC" >/dev/null 2>&1; then
        return 1
    fi
    cmp -s "$COP_T" "$TMP_ROOT/copilot-before.json"
}
check 'copilot merge rejects a source that carries chrome-devtools and leaves the target alone' \
    cop_rejects_chrome

# --- 9. installer wiring -----------------------------------------------------------

install_wiring() {
    "$PY" -I - "$ROOT/install.conf.yaml" <<'PY'
import sys
import yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
links = {}
for group in doc:
    if isinstance(group, dict) and "link" in group:
        links.update(group["link"])
entry = links.get("~/.config/ae/browser-mcp.json")
assert isinstance(entry, dict), "no link for ~/.config/ae/browser-mcp.json"
assert entry.get("path") == "claude/browser-mcp.json", entry
assert entry.get("create") is True, entry
commands = [c["command"] for g in doc if isinstance(g, dict) and "shell" in g
            for c in g["shell"] if isinstance(c, dict) and "command" in c]
assert "scripts/agy-mcp-retire.sh chrome-devtools" in commands, "no agy retire step for chrome-devtools"
PY
}
check 'install.conf.yaml links the opt-in file and retires chrome-devtools from agy' install_wiring

# --- 10. per-harness defaults ------------------------------------------------------

harness_defaults() {
    "$PY" -I - "$ROOT" "$CD_ARGS" "$CD_CMD" "$CD_HEADLESS_CMD" <<'PY'
import json, re, sys
try:
    import tomllib
except ImportError:
    import tomli as tomllib

root, want_args, want_cmd, want_headless = sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3]), json.loads(sys.argv[4])

def strip_jsonc(s):
    out, i, n, in_str = [], 0, len(s), False
    while i < n:
        c = s[i]
        if in_str:
            out.append(c)
            if c == "\\" and i + 1 < n:
                out.append(s[i + 1]); i += 2; continue
            if c == '"':
                in_str = False
            i += 1; continue
        if c == '"':
            in_str = True; out.append(c); i += 1; continue
        if s.startswith("//", i):
            j = s.find("\n", i); i = n if j < 0 else j; out.append(" "); continue
        if s.startswith("/*", i):
            j = s.find("*/", i + 2); i = j + 2; out.append(" "); continue
        out.append(c); i += 1
    return re.sub(r",(\s*[}\]])", r"\1", "".join(out))

codex = tomllib.load(open(root + "/codex/config.toml", "rb"))["mcp_servers"]["chrome-devtools"]
assert codex.get("enabled") is False, "codex chrome-devtools must carry enabled = false: %r" % codex
assert codex["command"] == "npx" and codex["args"] == want_args, codex

oc = json.loads(strip_jsonc(open(root + "/opencode/opencode.jsonc", encoding="utf-8").read()))
srv = oc["mcp"]["servers"]["chrome-devtools"]
assert srv.get("disabled") is True and "enabled" not in srv, "opencode chrome-devtools must carry disabled: true and no enabled key: %r" % srv
assert srv["command"] == want_cmd, srv
headless = oc["mcp"]["servers"]["chrome-devtools-headless"]
assert headless.get("disabled") is True and "enabled" not in headless, "opencode chrome-devtools-headless must carry disabled: true and no enabled key: %r" % headless
assert headless["command"] == want_headless, headless

grok = tomllib.load(open(root + "/grok/config.toml", "rb"))
assert "chrome-devtools" not in grok.get("mcp_servers", {}), "grok still declares chrome-devtools"

agy = json.load(open(root + "/antigravity/settings.json", encoding="utf-8"))
assert "chrome-devtools" not in agy.get("mcpServers", {}), "antigravity still declares chrome-devtools"
PY
}
check 'codex and opencode keep a disabled definition; grok and antigravity declare none' harness_defaults

# --- the retired names stay out of the closed sources ----------------------------

no_browser_in_defaults() {
    ! grep -Eq 'playwright' "$SOURCE" "$ROOT/codex/config.toml" "$ROOT/grok/config.toml" \
        "$ROOT/opencode/opencode.jsonc" "$ROOT/antigravity/settings.json"
}
check 'no default harness source declares playwright' no_browser_in_defaults

# --- 11-20. opt-in recording twin (-rec); frozen by browserrec-nav 2026-11-27 ----
# Oracle: .local/briefs/brief-browserrec.md invariants 1-6 and rulings, the lead
# ruling on TMPDIR and --filesystem-root, the chrome-devtools-mcp 1.14.0 package
# source (config/mcp-options.js:102-116 and 212-219) and the recording proof
# (.local/recproof/proof.md). Never read from the files under test.
# Interface frozen here:
#   bin/ae-browser-rec chrome-devtools|playwright, reaching the pinned npx server.
#   root:       $HOME/.local/share/ae/recordings, mode 700; no symlink on the
#               path from $HOME (exclusive) down to the root.
#   launch dir: <root>/<UTC yyyymmddTHHMMSSZ>-<session>-<seat>-<pid>, mode 700.
#               <pid> is the wrapper's parent (the harness). ae metadata names
#               it: the line launched.<slot>=<slot>:<uuid>:<pid> in
#               $AE_HOME/sessions/<session>/meta gives <session> (that dir's
#               name) and seat.<slot>=<seat>. The timestamp is the parent's
#               start time (ps lstart), never "now". Outside ae the name still
#               ends in -<pid>.
# A fake npx first on PATH records umask, TMPDIR and argv; nothing real starts.

REC_WRAPPER=$ROOT/bin/ae-browser-rec
REC_JSON=$ROOT/claude/browser-mcp-rec.json
REC_BASE=$(CDPATH='' cd -- "$TMP_ROOT" && pwd -P)/rec
REC_FAKE=$REC_BASE/fakebin
REC_AE=$REC_BASE/aehome
REC_STAMP_RE='[0-9]{8}T[0-9]{6}Z'
mkdir -p "$REC_FAKE" "$REC_AE/sessions/fixsess" "$REC_AE/sessions/othersess"
cat >"$REC_FAKE/npx" <<'EOF'
#!/bin/sh
{
    printf 'umask=%s\n' "$(umask)"
    printf 'tmpdir=%s\n' "${TMPDIR-}"
    printf 'discovery=%s\n' "${CHROME_DEVTOOLS_MCP_NO_CONFIG_DISCOVERY-}"
    for rec_a in "$@"; do printf 'arg=%s\n' "$rec_a"; done
} >"${REC_FAKE_OUT:?}"
EOF
chmod 755 "$REC_FAKE/npx"

# ae metadata: the test shell ($$) is the harness of slot spawned.9. Decoys: a pid
# that only starts with $$, and the same slot name in another session.
cat >"$REC_AE/sessions/fixsess/meta" <<EOF
seat.spawned.5=decoy
launched.spawned.5=spawned.5:00000000-0000-0000-0000-000000000005:${$}0
seat.spawned.9=fixseat
launched.spawned.9=spawned.9:00000000-0000-0000-0000-000000000009:$$
EOF
cat >"$REC_AE/sessions/othersess/meta" <<EOF
seat.spawned.9=wrongseat
launched.spawned.9=spawned.9:00000000-0000-0000-0000-000000000099:1
EOF

rec_mode() {
    "$PY" -I -c 'import os, sys; print(format(os.lstat(sys.argv[1]).st_mode & 0o777, "o"))' "$1"
}
rec_root() {
    printf '%s\n' "$1/.local/share/ae/recordings"
}
rec_run() { # rec_run <home> <out> <server...>: the test shell is the parent
    rr_home=$1
    rr_out=$2
    shift 2
    env -u TMUX -u TMUX_PANE HOME="$rr_home" AE_HOME="$REC_AE" PATH="$REC_FAKE:$PATH" \
        REC_FAKE_OUT="$rr_out" "$REC_WRAPPER" "$@" </dev/null >/dev/null 2>&1
}
rec_launch_dirs() { # matching launch dirs under <home>'s root, one per line
    find "$(rec_root "$1")" -mindepth 1 -maxdepth 1 -type d \
        -name '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-*' 2>/dev/null | sort
}
rec_count() {
    rec_launch_dirs "$1" | grep -c . || true
}
rec_stamp_is_start() { # <launch dir> <pid>: stamp = the pid's start, at least 2 s old
    [ -n "$1" ] || return 1
    "$PY" -I - "${1##*/}" "$(LC_ALL=C ps -o lstart= -p "$2" 2>/dev/null || echo gone)" "$(date +%s)" <<'PY'
import calendar, sys, time
name, lstart, now = sys.argv[1], " ".join(sys.argv[2].split()), int(sys.argv[3])
got = calendar.timegm(time.strptime(name[:16], "%Y%m%dT%H%M%SZ"))
if lstart != "gone":
    want = time.mktime(time.strptime(lstart, "%a %b %d %H:%M:%S %Y"))
    assert abs(got - want) <= 1, (name, lstart)
# Both wrappers ran at least 2 s apart after the parent started: not "now".
assert now - got >= 2, (name, now)
PY
}

# --- 11. the wrapper -------------------------------------------------------------

check 'bin/ae-browser-rec exists and is executable' test -x "$REC_WRAPPER"
if command -v shellcheck >/dev/null 2>&1; then
    check 'bin/ae-browser-rec is shellcheck-clean' shellcheck "$REC_WRAPPER"
fi

H_BAD=$REC_BASE/home-bad
mkdir -p "$H_BAD"
rec_rejects_unknown() {
    [ -x "$REC_WRAPPER" ] || return 1
    if rec_run "$H_BAD" "$REC_BASE/bad.out" firefox; then return 1; fi
    [ ! -e "$REC_BASE/bad.out" ] && [ "$(rec_count "$H_BAD")" = 0 ]
}
check 'the wrapper rejects an unknown server, execs nothing and creates no launch dir' rec_rejects_unknown

# --- 12. one launch dir per harness process, named from ae metadata ---------------

H_MAIN=$REC_BASE/home-main
mkdir -p "$H_MAIN"
CD_OUT=$REC_BASE/cd.out
PW_OUT=$REC_BASE/pw.out
rec_run "$H_MAIN" "$CD_OUT" chrome-devtools || true
sleep 2
rec_run "$H_MAIN" "$PW_OUT" playwright || true
REC_DIR=$(rec_launch_dirs "$H_MAIN" | head -n 1)

rec_shared_dir() {
    [ "$(rec_count "$H_MAIN")" = 1 ] &&
        printf '%s\n' "${REC_DIR##*/}" | grep -Eq "^${REC_STAMP_RE}-fixsess-fixseat-$$\$" &&
        rec_stamp_is_start "$REC_DIR" "$$"
}
check 'both servers of one harness, 2 s apart, share one dir <harness start>-fixsess-fixseat-<pid>' rec_shared_dir
rec_main_modes() {
    [ -n "$REC_DIR" ] && [ "$(rec_mode "$(rec_root "$H_MAIN")")" = 700 ] && [ "$(rec_mode "$REC_DIR")" = 700 ]
}
check 'the recording root and the launch dir are mode 700' rec_main_modes

# --- 13. chrome-devtools: pinned 1.14.0, 4 fps, output confined to the launch dir --

rec_cd_argv() {
    [ -n "$REC_DIR" ] && [ -f "$CD_OUT" ] || return 1
    "$PY" -I - "$CD_OUT" "$REC_DIR" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
d = sys.argv[2]
args = [l[4:] for l in lines if l.startswith("arg=")]
env = dict(l.split("=", 1) for l in lines if not l.startswith("arg="))
assert args[:2] == ["-y", "chrome-devtools-mcp@1.14.0"], args
want = {"--browser-url=http://127.0.0.1:9222", "--no-usage-statistics",
        "--no-performance-crux", "--screencast-fps=4", "--filesystem-root=" + d,
        "--page-id-routing", "--experimental-structured-content", "--no-experimental-screencast"}
# Exactly these: no legacy ffmpeg recorder, no unrestricted paths, no second browser.
assert sorted(args[2:]) == sorted(want), args
# screencast_start without filePath writes under os.tmpdir() (tools/screencast.js:12-15).
assert env["tmpdir"].rstrip("/") == d, env
assert env["discovery"] == "1", env
assert env["umask"].lstrip("0") == "77", env
PY
}
check 'chrome-devtools pins routing, structured output and native 4 fps recording, with discovery disabled' rec_cd_argv

# --- 14. playwright: pinned 0.0.84, isolated, WebM at 960x540 and 4 fps --------------

rec_pw_argv() {
    [ -n "$REC_DIR" ] && [ -f "$PW_OUT" ] || return 1
    "$PY" -I - "$PW_OUT" "$REC_DIR" <<'PY'
import json, os, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
d = sys.argv[2]
args = [l[4:] for l in lines if l.startswith("arg=")]
env = dict(l.split("=", 1) for l in lines if not l.startswith("arg="))
assert args[:3] == ["-y", "@playwright/mcp@0.0.84", "--headless"], args
rest = args[3:]
if len(rest) == 1 and rest[0].startswith("--config="):
    cfg = rest[0][len("--config="):]
else:
    assert len(rest) == 2 and rest[0] == "--config", args
    cfg = rest[1]
assert os.path.isabs(cfg) and os.path.dirname(cfg) == d, cfg
assert os.stat(cfg).st_mode & 0o077 == 0, oct(os.stat(cfg).st_mode)
c = json.load(open(cfg, encoding="utf-8"))
assert c["browser"]["isolated"] is True, c
rv = c["browser"]["contextOptions"]["recordVideo"]
assert rv == {"dir": d, "size": {"width": 960, "height": 540}, "fps": 4}, rv
assert env["umask"].lstrip("0") == "77", env
PY
}
check 'playwright runs 0.0.84 headless with a private config: isolated, recordVideo in the launch dir, 960x540, 4 fps' rec_pw_argv

# --- 15. a second harness gets its own dir, named from its own meta lines ----------

H_TWO=$REC_BASE/home-two
mkdir -p "$H_TWO"
env -u TMUX -u TMUX_PANE HOME="$H_TWO" AE_HOME="$REC_AE" PATH="$REC_FAKE:$PATH" REC_BASE="$REC_BASE" \
    sh -c 'printf "%s\n" "$$" >"$REC_BASE/two.pid"
printf "seat.spawned.7=twoseat\nlaunched.spawned.7=spawned.7:00000000-0000-0000-0000-000000000007:%s\n" "$$" >>"$REC_BASE/aehome/sessions/othersess/meta"
REC_FAKE_OUT=$REC_BASE/two-cd.out "$1" chrome-devtools
sleep 2
REC_FAKE_OUT=$REC_BASE/two-pw.out "$1" playwright
:' _ "$REC_WRAPPER" >/dev/null 2>&1 || true
REC_TWO_PID=$(cat "$REC_BASE/two.pid" 2>/dev/null || echo none)
rec_second_harness() {
    [ -f "$REC_BASE/two-cd.out" ] && [ -f "$REC_BASE/two-pw.out" ] || return 1
    [ "$(rec_count "$H_TWO")" = 1 ] || return 1
    rec_launch_dirs "$H_TWO" | grep -Eq "/${REC_STAMP_RE}-othersess-twoseat-$REC_TWO_PID\$"
}
check 'a second harness pid gets its own shared dir named from its own meta session and seat' rec_second_harness
rec_second_stamp() {
    rec_stamp_is_start "$(rec_launch_dirs "$H_TWO" | head -n 1)" "$REC_TWO_PID"
}
check 'the second dir carries the second harness start time' rec_second_stamp

# --- 16. outside ae the wrapper still records, keyed on its parent pid, promptly ----

H_NOAE=$REC_BASE/home-noae
mkdir -p "$H_NOAE"
rec_outside_ae() {
    [ -x "$REC_WRAPPER" ] || return 1
    t0=$(date +%s)
    env -u TMUX -u TMUX_PANE -u AE_HOME -u AE_SESSION -u AE_DIR -u AE_ORIGIN -u AE_MODE \
        HOME="$H_NOAE" PATH="$REC_FAKE:$PATH" REC_FAKE_OUT="$REC_BASE/noae.out" \
        "$REC_WRAPPER" playwright >/dev/null 2>&1 || return 1
    [ $(($(date +%s) - t0)) -le 10 ] || return 1
    [ -f "$REC_BASE/noae.out" ] && [ "$(rec_count "$H_NOAE")" = 1 ] &&
        rec_launch_dirs "$H_NOAE" | grep -Eq "/${REC_STAMP_RE}-[A-Za-z0-9._-]+-[A-Za-z0-9._-]+-$$\$"
}
check 'outside ae the wrapper records within 10 s into one dir ending in -<parent pid>' rec_outside_ae

# --- 17. hostile metadata cannot leave the root ---------------------------------------

H_TRAV=$REC_BASE/home-trav
mkdir -p "$H_TRAV" "$REC_AE/sessions/travsess"
env -u TMUX -u TMUX_PANE HOME="$H_TRAV" AE_HOME="$REC_AE" PATH="$REC_FAKE:$PATH" REC_BASE="$REC_BASE" \
    sh -c 'printf "seat.spawned.6=../../esc x/*\nlaunched.spawned.6=spawned.6:00000000-0000-0000-0000-000000000006:%s\n" "$$" >"$REC_BASE/aehome/sessions/travsess/meta"
REC_FAKE_OUT=$REC_BASE/trav.out "$1" chrome-devtools
:' _ "$REC_WRAPPER" >/dev/null 2>&1 || true
rec_no_traversal() {
    [ -x "$REC_WRAPPER" ] || return 1
    rt_root=$(rec_root "$H_TRAV")
    [ -z "$(find "$H_TRAV" -mindepth 1 \! -path "$H_TRAV/.local" \! -path "$H_TRAV/.local/share" \
        \! -path "$H_TRAV/.local/share/ae" \! -path "$rt_root" \! -path "$rt_root/*")" ] || return 1
    [ -z "$(find "$REC_BASE" -name 'esc*' \! -path "$rt_root/*")" ] || return 1
    [ -z "$(find "$rt_root" -mindepth 2 -type d 2>/dev/null)" ] || return 1
    for e in "$rt_root"/*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        [ -d "$e" ] && [ ! -L "$e" ] || continue
        printf '%s\n' "${e##*/}" | grep -Eq "^${REC_STAMP_RE}-[A-Za-z0-9._-]+-[0-9]+\$" || return 1
    done
}
check 'a seat name with ../, spaces and * creates nothing outside the root and no nested dir' rec_no_traversal

# --- 18. retention: 14 days, matching dirs only, never through a symlink -------------

H_PRUNE=$REC_BASE/home-prune
P_ROOT=$(rec_root "$H_PRUNE")
"$PY" -I - "$P_ROOT" "$REC_BASE/outside-target" >"$REC_BASE/prune.names" <<'PY'
import os, sys, time
root, outside = sys.argv[1], sys.argv[2]
os.makedirs(root)
os.chmod(root, 0o755)
now = time.time()
def stamp(days):
    return time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(now - days * 86400))
def age(p, days, link=False):
    t = now - days * 86400
    os.utime(p, (t, t), follow_symlinks=not link)
old = os.path.join(root, stamp(15) + "-s-a-111")
os.mkdir(old)
open(os.path.join(old, "page.webm"), "w").close()
age(os.path.join(old, "page.webm"), 15)
age(old, 15)
young = os.path.join(root, stamp(13) + "-s-a-222")
os.mkdir(young)
age(young, 13)
other = os.path.join(root, "notes-old")
os.mkdir(other)
age(other, 15)
os.makedirs(outside)
open(os.path.join(outside, "precious"), "w").close()
age(os.path.join(outside, "precious"), 15)
age(outside, 15)
link = os.path.join(root, stamp(16) + "-s-a-333")
os.symlink(outside, link)
age(link, 16, link=True)
print(os.path.basename(old))
print(os.path.basename(young))
PY
P_OLD=$(sed -n 1p "$REC_BASE/prune.names")
P_YOUNG=$(sed -n 2p "$REC_BASE/prune.names")
rec_run "$H_PRUNE" "$REC_BASE/prune.out" playwright || true
rec_pruned() {
    [ -f "$REC_BASE/prune.out" ] && [ ! -e "$P_ROOT/$P_OLD" ]
}
check 'a -rec launch prunes a matching launch dir older than 14 days' rec_pruned
check 'a -rec launch keeps a 13-day-old launch dir' test -d "$P_ROOT/$P_YOUNG"
check 'a -rec launch keeps a non-matching old dir' test -d "$P_ROOT/notes-old"
check 'pruning never follows a symlinked launch dir' test -f "$REC_BASE/outside-target/precious"
rec_prune_root_mode() {
    [ "$(rec_mode "$P_ROOT")" = 700 ]
}
check 'an existing 755 root ends at mode 700' rec_prune_root_mode

# --- 19. a symlink at or above the root is refused -----------------------------------

H_LNK1=$REC_BASE/home-link-ae
H_LNK2=$REC_BASE/home-link-root
mkdir -p "$H_LNK1/.local/share" "$H_LNK2/.local/share/ae" "$REC_BASE/escape-ae" "$REC_BASE/escape-root"
ln -s "$REC_BASE/escape-ae" "$H_LNK1/.local/share/ae"
ln -s "$REC_BASE/escape-root" "$H_LNK2/.local/share/ae/recordings"
"$PY" -I - "$REC_BASE/escape-root" <<'PY'
import os, sys, time
t = time.time() - 15 * 86400
p = os.path.join(sys.argv[1], time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(t)) + "-s-a-999")
os.mkdir(p)
os.utime(p, (t, t))
PY
rec_refuses_link() { # <home> <escape dir> <out> <entries expected in escape dir>
    [ -x "$REC_WRAPPER" ] || return 1
    if rec_run "$1" "$3" chrome-devtools; then return 1; fi
    [ ! -e "$3" ] && [ "$(find "$2" -mindepth 1 | wc -l | tr -d ' ')" = "$4" ]
}
check 'a symlinked ~/.local/share/ae is refused: no exec, nothing written through it' \
    rec_refuses_link "$H_LNK1" "$REC_BASE/escape-ae" "$REC_BASE/lnk1.out" 0
check 'a symlinked recordings root is refused: no exec, no prune through it' \
    rec_refuses_link "$H_LNK2" "$REC_BASE/escape-root" "$REC_BASE/lnk2.out" 1

# --- 20. the -rec JSON and the installer ----------------------------------------

check 'claude/browser-mcp-rec.json holds exactly chrome-devtools and playwright' \
    jq_true "$REC_JSON" 'keys == ["mcpServers"] and (.mcpServers | keys == ["chrome-devtools", "playwright"])'
rec_json_portable() {
    [ -f "$REC_JSON" ] && ! grep -Eq '@latest|/Users/|/home/' "$REC_JSON"
}
check 'the -rec JSON names no user-specific absolute path and no @latest' rec_json_portable
rec_json_spawns() { # spawn each server literally, no shell over the JSON
    H_JSON=$REC_BASE/home-json
    mkdir -p "$H_JSON/.local/bin"
    ln -sf "$REC_WRAPPER" "$H_JSON/.local/bin/ae-browser-rec"
    ln -s "$ROOT/bin/ae-browser-rec-guard.mjs" "$H_JSON/.local/bin/ae-browser-rec-guard.mjs"
    "$PY" -I - "$REC_JSON" "$H_JSON" "$REC_FAKE" "$REC_BASE" "$REC_AE" <<'PY'
import json, os, subprocess, sys
src, home, fake, base, aehome = sys.argv[1:6]
servers = json.load(open(src, encoding="utf-8"))["mcpServers"]
want = {"chrome-devtools": "chrome-devtools-mcp@1.14.0", "playwright": "@playwright/mcp@0.0.84"}
for name, pkg in want.items():
    s = servers[name]
    out = os.path.join(base, "json-%s.out" % name)
    env = {k: v for k, v in os.environ.items() if not k.startswith("TMUX")}
    env.update(HOME=home, AE_HOME=aehome, REC_FAKE_OUT=out,
               PATH=os.pathsep.join([fake, os.path.join(home, ".local/bin"), env.get("PATH", "")]))
    env.update(s.get("env", {}))
    subprocess.run([s["command"], *s.get("args", [])], env=env, stdin=subprocess.DEVNULL,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=True)
    args = [l[4:] for l in open(out, encoding="utf-8").read().splitlines() if l.startswith("arg=")]
    assert args[:2] == ["-y", pkg], (name, args)
assert servers["playwright"].get("env", {}).get("DISPLAY") == "", servers["playwright"]
PY
}
check 'each -rec JSON server, spawned literally under a temp HOME, reaches the wrapper and its pin' rec_json_spawns

rec_install_wiring() {
    "$PY" -I - "$ROOT/install.conf.yaml" <<'PY'
import sys
import yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
links = {}
for group in doc:
    if isinstance(group, dict) and "link" in group:
        links.update(group["link"])
def path_of(e):
    return e if isinstance(e, str) else (e or {}).get("path")
j = links.get("~/.config/ae/browser-mcp-rec.json")
assert isinstance(j, dict) and j.get("path") == "claude/browser-mcp-rec.json" and j.get("create") is True, j
w = links.get("~/.local/bin/ae-browser-rec")
assert path_of(w) == "bin/ae-browser-rec", w
g = links.get("~/.local/bin/ae-browser-rec-guard.mjs")
assert path_of(g) == "bin/ae-browser-rec-guard.mjs", g
PY
}
check 'install.conf.yaml links the -rec JSON, wrapper and Chrome guard' rec_install_wiring
# --- 21. base Playwright has a separate output root and no recording config -----

H_BASE=$REC_BASE/home-playwright-base
BASE_ROOT=$H_BASE/.local/share/ae/playwright-output
BASE_OUT=$REC_BASE/playwright-base.out
mkdir -p "$BASE_ROOT/$P_OLD" "$BASE_ROOT/$P_YOUNG"
chmod 755 "$BASE_ROOT"
ln -s "$REC_BASE/outside-target" "$BASE_ROOT/$P_OLD/escape"
ln -s "$REC_BASE/outside-target" "$BASE_ROOT/${P_OLD%-*}-333"
rec_run "$H_BASE" "$BASE_OUT" playwright-base || true

base_pw_argv() {
    "$PY" -I - "$BASE_OUT" "$BASE_ROOT" "$$" <<'PY'
from pathlib import Path
import re, sys

out, root = map(Path, sys.argv[1:3])
pid = sys.argv[3]
lines = out.read_text().splitlines()
args = [line[4:] for line in lines if line.startswith("arg=")]
assert args[:4] == ["-y", "@playwright/mcp@0.0.84", "--headless", "--output-dir"], args
assert len(args) == 5, args
launch = Path(args[4])
assert launch.parent == root, launch
assert re.fullmatch(rf"[0-9]{{8}}T[0-9]{{6}}Z-fixsess-fixseat-{pid}", launch.name), launch
assert root.stat().st_mode & 0o777 == 0o700
assert launch.stat().st_mode & 0o777 == 0o700
assert not list(launch.iterdir()), launch
assert next(line[6:] for line in lines if line.startswith("umask=")).lstrip("0") == "77", lines
PY
}
check 'base Playwright runs 0.0.84 headless with a private output dir and no recording config' base_pw_argv
check 'base Playwright creates no recordings root' test ! -e "$(rec_root "$H_BASE")"
check 'a base Playwright launch prunes a matching launch dir older than 14 days' test ! -e "$BASE_ROOT/$P_OLD"
check 'a base Playwright launch keeps a 13-day-old launch dir' test -d "$BASE_ROOT/$P_YOUNG"
check 'base pruning keeps an old symlink' test -L "$BASE_ROOT/${P_OLD%-*}-333"
check 'base pruning never follows symlinks' test -f "$REC_BASE/outside-target/precious"


# --- 22. unanswered cancellations release capacity and keep typed IDs reserved --

rec_cancelled_requests() (
    mode=$1
    home_dir=$REC_BASE/home-cancel-$mode
    mkdir -p "$home_dir/bin" "$home_dir/peer"
    cat >"$home_dir/bin/npx" <<'EOF'
#!/bin/sh
exec node "$FAKE_PEER" "$@"
EOF
    chmod 755 "$home_dir/bin/npx"
    "$PY" -I - "$REC_WRAPPER" "$home_dir" "$ROOT/tests/browser-rec-guard/fake-peer.mjs" "$mode" <<'PY'
import json, os, select, subprocess, sys, time
from pathlib import Path

wrapper, directory, peer, mode = sys.argv[1:]
home = Path(directory)
env = {k: v for k, v in os.environ.items() if k not in {"AE_HOME", "AE_SESSION", "TMUX_PANE"}}
env.update(HOME=directory, PATH=os.pathsep.join([str(home / "bin"), env["PATH"]]),
           AE_BROWSER_REC_TEST_URL="http://127.0.0.1:1", FAKE_PEER=peer,
           FAKE_DIR=str(home / "peer"), FAKE_WRITE_ROOT=directory)

def frame(**fields):
    return json.dumps(dict(jsonrpc="2.0", **fields)) + "\n"

def call(id, name, arguments=None, delay=0):
    return frame(id=id, method="tools/call", params={"name": name,
        "arguments": arguments or {}, "_meta": {"fakeDelayMs": delay}})

def cancel(id):
    return frame(method="notifications/cancelled", params={"requestId": id})

with subprocess.Popen([wrapper, "chrome-devtools"], cwd=home, env=env, text=True,
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as guard:
    replies = {}
    buffer = b""

    def read_until(id):
        global buffer
        deadline = time.monotonic() + 5
        while id not in replies:
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([guard.stdout], [], [], remaining)[0], f"no reply for {id}"
            chunk = os.read(guard.stdout.fileno(), 65536)
            assert chunk, guard.stderr.read()
            *lines, buffer = (buffer + chunk).split(b"\n")
            for response in map(json.loads, lines):
                replies[response["id"]] = response
        return replies[id]

    try:
        guard.stdin.write(frame(id=1, method="initialize", params={"protocolVersion": "2025-11-25",
            "capabilities": {}, "clientInfo": {"name": "cancellation-test", "version": "1"}}))
        guard.stdin.flush()
        assert read_until(1)["result"]["protocolVersion"] == "2025-11-25"
        guard.stdin.write(frame(method="notifications/initialized"))
        if mode == "capacity":
            payload = ''.join(call(id, "take_snapshot", {"pageId": 1}, 60000) + cancel(id)
                              for id in range(100, 1130))
        else:
            guard.stdin.write(call(10, "select_page", {"pageId": 2}, 250) + cancel(10) +
                              call(10, "new_page", {"url": "https://own.example/cancelled-id"}))
            guard.stdin.flush()
            deadline = time.monotonic() + 5
            old_replied = False
            while time.monotonic() < deadline and not old_replied:
                logs = list((home / "peer").glob("peer-*.jsonl"))
                if logs:
                    old_replied = any(e.get("dir") == "out" and e.get("msg", {}).get("id") == 10
                                      for e in map(json.loads, logs[0].read_text().splitlines()))
                if not old_replied:
                    time.sleep(.025)
            assert old_replied, "the peer did not emit its late reply"
            payload = ""
        guard.stdin.write(payload + call(5000, "list_pages"))
        guard.stdin.flush()
        listing = read_until(5000)
        assert "## Pages" in listing["result"]["content"][0]["text"], listing
        if mode == "reuse":
            assert "error" in replies[10], replies[10]
            guard.stdin.write(call(11, "screencast_start", {"pageId": 2}))
            guard.stdin.flush()
            refusal = read_until(11)
            assert refusal["result"]["isError"] is True, refusal
            events = map(json.loads, next((home / "peer").glob("peer-*.jsonl")).read_text().splitlines())
            forwarded = {e["msg"].get("params", {}).get("name") for e in events if e.get("dir") == "in"}
            assert not {"new_page", "screencast_start"} & forwarded, forwarded
        _, stderr = guard.communicate(timeout=10)
        assert guard.returncode == 0, stderr
    finally:
        if guard.poll() is None:
            guard.terminate()
            guard.wait(timeout=6)
PY
)
check 'the Chrome guard retains capacity after 1,030 unanswered cancellations' rec_cancelled_requests capacity
check 'the Chrome guard refuses reuse of a cancelled ID and drops its late reply' rec_cancelled_requests reuse

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
