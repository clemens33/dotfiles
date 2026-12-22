#!/bin/sh
# Contract test for the extra Claude Code identities of the public layer.
#
# Requirements under test, per identity (claude-p, claude-m):
#   - the fish function starts `claude` with CLAUDE_CONFIG_DIR set to the
#     identity's own directory, passes every argument through unchanged, and
#     does not leak the variable into the calling shell;
#   - install.conf.yaml creates the directory and links the status line, the
#     display hook and the merged skills directory.
# MCP merge, folder trust, contract and settings have their own tests.
#
# `~/...` and `$HOME/...` below are literal patterns matched against
# install.conf.yaml, never paths this script resolves.
# shellcheck disable=SC2088,SC2016
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
CONF=$ROOT/install.conf.yaml
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-claude-identities.XXXXXX")
# Canonical path: macOS sets TMPDIR with a trailing slash, and fish normalizes
# the resulting double slash, so the two sides would differ in spelling only.
TMP_ROOT=$(CDPATH='' cd -- "$TMP_ROOT" && pwd -P)
trap 'rm -rf "$TMP_ROOT"' EXIT HUP INT TERM

PASS=0
FAIL=0
ok() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf 'FAIL: %s\n' "$1" >&2; FAIL=$((FAIL + 1)); }
check() {
    desc=$1
    shift
    if "$@"; then ok "$desc"; else bad "$desc"; fi
}
has_line() { grep -Fqx -- "$1" "$CONF"; }
# links <target> <source>: the link entry and, on the next line, its source.
links() { grep -Fx -A1 -- "    $1:" "$CONF" | grep -Fqx -- "      path: $2"; }

# run_skills_block <id>: extract the identity's skills shell block from
# install.conf.yaml and run it under /bin/sh (what ./install pins) in a temp HOME.
run_skills_block() {
    awk -v start="        dst=\"\$HOME/.$1/skills\"" '
        $0 == start { on = 1 }
        on && /^      description:/ { exit }
        on { print }
    ' "$CONF" >"$TMP_ROOT/block.sh"
    [ -s "$TMP_ROOT/block.sh" ] && HOME="$TMP_ROOT/home" /bin/sh "$TMP_ROOT/block.sh"
}
skills_link_works() {
    mkdir -p "$TMP_ROOT/home/.claude/skills" "$TMP_ROOT/home/.$1"
    run_skills_block "$1" >/dev/null 2>&1 &&
        [ "$(readlink "$TMP_ROOT/home/.$1/skills")" = "$TMP_ROOT/home/.claude/skills" ]
}
# A real directory in the way is reported and left alone.
skills_dir_is_kept() {
    rm -f "$TMP_ROOT/home/.$1/skills"
    mkdir "$TMP_ROOT/home/.$1/skills"
    run_skills_block "$1" 2>&1 | grep -q '^WARN: ' &&
        [ -d "$TMP_ROOT/home/.$1/skills" ] && [ ! -L "$TMP_ROOT/home/.$1/skills" ]
}

mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/home"
cat >"$TMP_ROOT/bin/claude" <<'STUB'
#!/bin/sh
printf 'dir=%s\n' "${CLAUDE_CONFIG_DIR:-unset}"
for arg do printf 'arg=%s\n' "$arg"; done
STUB
chmod +x "$TMP_ROOT/bin/claude"

for id in claude-p claude-m; do
    check "$id: install creates ~/.$id" has_line "    - ~/.$id"
    check "$id: install links the status line" links "~/.$id/statusline.sh" claude/statusline.sh
    check "$id: install links the display hook" \
        links "~/.$id/hooks/timestamp-display.sh" claude/hooks/timestamp-display.sh
    check "$id: install links the merged skills directory" skills_link_works "$id"
    check "$id: install keeps a real skills directory and warns" skills_dir_is_kept "$id"

    if ! command -v fish >/dev/null 2>&1; then
        printf 'SKIP: %s: fish function (fish not installed)\n' "$id"
        continue
    fi
    printf 'dir=%s\narg=-p\narg=two words\nafter=unset\n' "$TMP_ROOT/home/.$id" >"$TMP_ROOT/want"
    env -u CLAUDE_CONFIG_DIR HOME="$TMP_ROOT/home" PATH="$TMP_ROOT/bin:$PATH" \
        fish --no-config -c 'source $argv[1]; $argv[2] -p "two words"
            set -q CLAUDE_CONFIG_DIR; and echo after=set; or echo after=unset' \
        "$ROOT/fish/functions/$id.fish" "$id" >"$TMP_ROOT/got" 2>&1 || true
    check "$id: starts claude with its own config dir and unchanged arguments" \
        cmp -s "$TMP_ROOT/want" "$TMP_ROOT/got"
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
