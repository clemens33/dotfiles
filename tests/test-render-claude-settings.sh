#!/bin/sh
# Tests for scripts/render-claude-settings.sh.
#
# Requirement under test: in claude-p, claude-m and claude-mic sessions the contract must
# load once. Claude Code also loads ~/.claude/CLAUDE.md as the ancestor project
# file of $HOME, next to the profile's own copy, so the profile homes exclude
# that one path through claudeMdExcludes. ~/.claude/settings.json is shared with
# plain `claude` (where the file is the user memory) and must stay untouched.
# The profile homes get a RENDERED settings.json: the one canonical source
# (claude/settings.json) plus the exclude, never a second hand-kept file.
#
# Expected outcomes come from those requirements and from fixtures written in
# this file, not from the script's own output. The fixture source lives in a
# throwaway root: a regression that wrote through a symlink would corrupt the
# fixture, never this repo's claude/settings.json.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
SCRIPT=$ROOT/scripts/render-claude-settings.sh
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-render-claude-settings.XXXXXX")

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
    if "$@"; then ok "$desc"; else bad "$desc"; fi
}

contains() {
    grep -Fq -- "$2" "$1"
}

not_contains() {
    ! grep -Fq -- "$2" "$1"
}

sha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{ print $1 }'
    else
        sha256sum "$1" | awk '{ print $1 }'
    fi
}

inode() {
    ls -i "$1" | awk '{ print $1 }'
}

FIXTURE='{
  "model": "opus",
  "permissions": { "deny": ["Bash(rm -rf /)"], "defaultMode": "bypassPermissions" },
  "enabledPlugins": { "alpha@market": true, "beta@market": false },
  "autoMemoryEnabled": true
}'

# make_root <name>: a root with the script symlinked in and a fixture source.
make_root() {
    root=$TMP_ROOT/$1
    mkdir -p "$root/scripts" "$root/claude"
    ln -s "$SCRIPT" "$root/scripts/render-claude-settings.sh"
    printf '%s\n' "$FIXTURE" >"$root/claude/settings.json"
}

# make_home <name> <identity dirs...>
make_home() {
    home=$TMP_ROOT/$1
    shift
    mkdir -p "$home"
    for dir do
        mkdir -p "$home/$dir"
    done
}

# legacy_links <root> <home> <dirs...>: the pre-fix install state, every
# identity's settings.json a symlink to the canonical source.
legacy_links() {
    lr=$TMP_ROOT/$1
    lh=$TMP_ROOT/$2
    shift 2
    for dir do
        ln -s "$lr/claude/settings.json" "$lh/$dir/settings.json"
    done
}

# render <root> <home> [args...] — never inherits the caller's HOME.
render() {
    r=$TMP_ROOT/$1
    h=$TMP_ROOT/$2
    shift 2
    HOME=$h sh "$r/scripts/render-claude-settings.sh" "$@"
}

# render_quiet <root> <home> [args...]: same, output discarded (for check).
render_quiet() {
    render "$@" >/dev/null 2>&1
}

# json_is <file> <jq-boolean-program>: true when the program is true for the file.
json_is() {
    jq -e "$2" "$1" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# 1. Install on the legacy state: symlinks become rendered regular files
# ---------------------------------------------------------------------------
make_root a
make_home h1 .claude .claude-p .claude-m .claude-mic
legacy_links a h1 .claude .claude-p .claude-m .claude-mic
src_before=$(sha256 "$TMP_ROOT/a/claude/settings.json")
render a h1 >"$TMP_ROOT/out1" 2>"$TMP_ROOT/err1" || bad "render exited non-zero"

for id in .claude-p .claude-m .claude-mic; do
    t=$TMP_ROOT/h1/$id/settings.json
    check "$id/settings.json is a regular file, not a symlink" test -f "$t" -a ! -L "$t"
    check "$id/settings.json excludes exactly the HOME contract path" \
        json_is "$t" ".claudeMdExcludes == [\"$TMP_ROOT/h1/.claude/CLAUDE.md\"]"
    check "$id/settings.json keeps every source key and value" \
        json_is "$t" "del(.claudeMdExcludes) == $FIXTURE"
done
check 'canonical source is byte-identical (no write-through)' \
    test "$(sha256 "$TMP_ROOT/a/claude/settings.json")" = "$src_before"
check 'plain ~/.claude/settings.json is still a symlink to the source' \
    test "$(readlink "$TMP_ROOT/h1/.claude/settings.json")" = "$TMP_ROOT/a/claude/settings.json"
check 'plain ~/.claude has no exclude (the contract is its user memory)' \
    not_contains "$TMP_ROOT/a/claude/settings.json" claudeMdExcludes
check 'summary reports three renders' contains "$TMP_ROOT/out1" 'settings: 3 rendered'

# ---------------------------------------------------------------------------
# 2. The excluded path is the one render-contract.sh writes for plain claude
# ---------------------------------------------------------------------------
check 'render-contract.sh still writes the excluded path' \
    contains "$ROOT/scripts/render-contract.sh" '$HOME/.claude|$HOME/.claude/CLAUDE.md'

# ---------------------------------------------------------------------------
# 3. Idempotence and --check
# ---------------------------------------------------------------------------
ino=$(inode "$TMP_ROOT/h1/.claude-p/settings.json")
render a h1 >"$TMP_ROOT/out3" 2>&1 || bad "second render exited non-zero"
check 'second render writes nothing' contains "$TMP_ROOT/out3" 'settings: 0 rendered'
check 'second render leaves the file in place' \
    test "$(inode "$TMP_ROOT/h1/.claude-p/settings.json")" = "$ino"
check '--check is clean after render' render_quiet a h1 --check

make_home h2 .claude .claude-p .claude-mic
legacy_links a h2 .claude-p
if render a h2 --check >"$TMP_ROOT/out3b" 2>&1; then
    bad '--check accepted a legacy symlink'
else
    ok '--check fails on a legacy symlink'
fi
check '--check labels the legacy symlink' contains "$TMP_ROOT/out3b" "legacy $TMP_ROOT/h2/.claude-p/settings.json"
check '--check does not mutate' test -L "$TMP_ROOT/h2/.claude-p/settings.json"

# A formatting-only rewrite is not drift: Claude Code may reserialise the file.
jq -c . "$TMP_ROOT/h1/.claude-p/settings.json" >"$TMP_ROOT/compact.json"
cp "$TMP_ROOT/compact.json" "$TMP_ROOT/h1/.claude-p/settings.json"
check '--check ignores formatting-only changes' render_quiet a h1 --check

# ---------------------------------------------------------------------------
# 4. Drift: nested runtime change, source edit, foreign symlink
# ---------------------------------------------------------------------------
jq '.enabledPlugins."gamma@market" = true | .model = "sonnet"' "$TMP_ROOT/h1/.claude-p/settings.json" \
    >"$TMP_ROOT/drift.json"
cp "$TMP_ROOT/drift.json" "$TMP_ROOT/h1/.claude-p/settings.json"
if render a h1 --check >"$TMP_ROOT/out4" 2>&1; then
    bad '--check accepted a runtime change'
else
    ok '--check fails on a runtime change'
fi
check '--check marks the target stale' contains "$TMP_ROOT/out4" "stale $TMP_ROOT/h1/.claude-p/settings.json"
check '--check names the top-level key' contains "$TMP_ROOT/out4" 'differs: model'
check '--check names the top-level object key' contains "$TMP_ROOT/out4" 'differs: enabledPlugins'
check '--check names the first nested key' contains "$TMP_ROOT/out4" 'differs: enabledPlugins.gamma@market'
check '--check does not list unchanged keys' not_contains "$TMP_ROOT/out4" 'differs: permissions'
check '--check does not mutate a stale target' \
    json_is "$TMP_ROOT/h1/.claude-p/settings.json" '.model == "sonnet"'

render a h1 >"$TMP_ROOT/out4b" 2>"$TMP_ROOT/err4b" || bad "overwrite render exited non-zero"
check 'install warns before it overwrites a runtime change' contains "$TMP_ROOT/err4b" 'WARN'
check 'install warning names the differing nested key' contains "$TMP_ROOT/err4b" 'differs: enabledPlugins.gamma@market'
check 'install restores the source value' json_is "$TMP_ROOT/h1/.claude-p/settings.json" '.model == "opus"'

printf '%s\n' "$FIXTURE" | jq '.model = "haiku"' >"$TMP_ROOT/a/claude/settings.json"
if render a h1 --check >"$TMP_ROOT/out4c" 2>&1; then
    bad '--check missed a source edit'
else
    ok '--check fails after the canonical source changes'
fi
check '--check reports the source edit as stale' contains "$TMP_ROOT/out4c" "stale $TMP_ROOT/h1/.claude-p/settings.json"
printf '%s\n' "$FIXTURE" >"$TMP_ROOT/a/claude/settings.json"

make_home h3 .claude .claude-p
mkdir -p "$TMP_ROOT/elsewhere"
printf '{"model":"x"}\n' >"$TMP_ROOT/elsewhere/settings.json"
ln -s "$TMP_ROOT/elsewhere/settings.json" "$TMP_ROOT/h3/.claude-p/settings.json"
if render a h3 --check >"$TMP_ROOT/out4d" 2>&1; then
    bad '--check accepted a foreign symlink'
else
    ok '--check fails on a foreign symlink'
fi
check '--check labels a foreign symlink stale, not legacy' contains "$TMP_ROOT/out4d" "stale $TMP_ROOT/h3/.claude-p/settings.json"
check '--check does not call a foreign symlink legacy' not_contains "$TMP_ROOT/out4d" 'legacy '
check 'foreign symlink target file is untouched' contains "$TMP_ROOT/elsewhere/settings.json" '{"model":"x"}'
render a h3 >"$TMP_ROOT/out4e" 2>"$TMP_ROOT/err4e" || bad "foreign symlink render exited non-zero"
check 'install replaces a foreign symlink with a regular file' test -f "$TMP_ROOT/h3/.claude-p/settings.json" -a ! -L "$TMP_ROOT/h3/.claude-p/settings.json"
check 'install never wrote through a foreign symlink' contains "$TMP_ROOT/elsewhere/settings.json" '{"model":"x"}'

# Presence counts, not only value: an absent key and an explicit null differ.
make_root n
printf '{"enabledPlugins":{}}\n' >"$TMP_ROOT/n/claude/settings.json"
make_home h11 .claude-p
render n h11 >/dev/null 2>&1 || bad "null-case render exited non-zero"
jq '.runtime = null | .enabledPlugins.x = null' "$TMP_ROOT/h11/.claude-p/settings.json" >"$TMP_ROOT/null-add.json"
cp "$TMP_ROOT/null-add.json" "$TMP_ROOT/h11/.claude-p/settings.json"
render n h11 --check >"$TMP_ROOT/out4h" 2>&1 || true
check 'added null top-level key is reported' contains "$TMP_ROOT/out4h" 'differs: runtime'
check 'added null nested key is reported' contains "$TMP_ROOT/out4h" 'differs: enabledPlugins.x'
check 'the object holding the added null key is reported' contains "$TMP_ROOT/out4h" 'differs: enabledPlugins'

printf '{"a":null,"enabledPlugins":{"x":null}}\n' >"$TMP_ROOT/n/claude/settings.json"
jq -n --arg p "$TMP_ROOT/h11/.claude/CLAUDE.md" '{enabledPlugins:{}, claudeMdExcludes:[$p]}' >"$TMP_ROOT/h11/.claude-p/settings.json"
render n h11 --check >"$TMP_ROOT/out4i" 2>&1 || true
check 'removed null top-level key is reported' contains "$TMP_ROOT/out4i" 'differs: a'
check 'removed null nested key is reported' contains "$TMP_ROOT/out4i" 'differs: enabledPlugins.x'
render n h11 >/dev/null 2>"$TMP_ROOT/err4i" || bad "null-removal render exited non-zero"
check 'install warning names the removed null key' contains "$TMP_ROOT/err4i" 'differs: a'
check 'install restores the null keys from the source' \
    json_is "$TMP_ROOT/h11/.claude-p/settings.json" 'has("a") and .a == null and (.enabledPlugins | has("x"))'

# The legacy label is for this repository only: a sibling worktree of the same
# repo counts (a worktree running the checks sees the live checkout's links),
# the claude/settings.json of any other repository does not.
git_commit() { # git_commit <repo>: commit everything, no identity or signing config needed
    git -C "$1" add -A >/dev/null 2>&1
    git -C "$1" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false \
        commit -q -m init >/dev/null 2>&1
}
make_root g
git -C "$TMP_ROOT/g" init -q >/dev/null 2>&1
printf 'scripts\n' >"$TMP_ROOT/g/.gitignore"
git_commit "$TMP_ROOT/g"
git -C "$TMP_ROOT/g" worktree add -q "$TMP_ROOT/g-sibling" >/dev/null 2>&1
mkdir -p "$TMP_ROOT/other-repo/claude"
printf '{"model":"other"}\n' >"$TMP_ROOT/other-repo/claude/settings.json"
git -C "$TMP_ROOT/other-repo" init -q >/dev/null 2>&1
git_commit "$TMP_ROOT/other-repo"
check 'fixture: sibling worktree has its own claude/settings.json' test -f "$TMP_ROOT/g-sibling/claude/settings.json"

make_home h9 .claude-p
ln -s "$TMP_ROOT/g-sibling/claude/settings.json" "$TMP_ROOT/h9/.claude-p/settings.json"
if render g h9 --check >"$TMP_ROOT/out4f" 2>&1; then
    bad '--check accepted a symlink into a sibling worktree'
else
    ok '--check fails on a sibling-worktree symlink (not yet migrated)'
fi
check 'sibling-worktree symlink is legacy' contains "$TMP_ROOT/out4f" "legacy $TMP_ROOT/h9/.claude-p/settings.json"
check 'sibling-worktree symlink is not stale' not_contains "$TMP_ROOT/out4f" 'stale '

make_home h10 .claude-p
ln -s "$TMP_ROOT/other-repo/claude/settings.json" "$TMP_ROOT/h10/.claude-p/settings.json"
if render g h10 --check >"$TMP_ROOT/out4g" 2>&1; then
    bad '--check accepted a symlink into another repository'
else
    ok '--check fails on a symlink into another repository'
fi
check 'other-repo symlink is stale' contains "$TMP_ROOT/out4g" "stale $TMP_ROOT/h10/.claude-p/settings.json"
check 'other-repo symlink is not legacy' not_contains "$TMP_ROOT/out4g" 'legacy '
render g h10 >/dev/null 2>&1 || bad "other-repo symlink render exited non-zero"
check 'install replaces an other-repo symlink with a regular file' \
    test -f "$TMP_ROOT/h10/.claude-p/settings.json" -a ! -L "$TMP_ROOT/h10/.claude-p/settings.json"
check 'install never wrote through into the other repository' \
    contains "$TMP_ROOT/other-repo/claude/settings.json" '{"model":"other"}'

# ---------------------------------------------------------------------------
# 5. Identity gating: an absent identity is skipped, never created
# ---------------------------------------------------------------------------
make_home h4 .claude .claude-p
render a h4 >"$TMP_ROOT/out5" 2>&1 || bad "render without .claude-m and .claude-mic exited non-zero"
check 'absent ~/.claude-m is not created' test ! -e "$TMP_ROOT/h4/.claude-m"
check 'absent ~/.claude-mic is not created' test ! -e "$TMP_ROOT/h4/.claude-mic"
check 'present ~/.claude-p is rendered' test -f "$TMP_ROOT/h4/.claude-p/settings.json"
check 'summary counts the skipped identities' contains "$TMP_ROOT/out5" '2 skipped'
check '--check passes with the identity absent' render_quiet a h4 --check

# ---------------------------------------------------------------------------
# 6. Source already carries an exclude: kept, not duplicated, not replaced
# ---------------------------------------------------------------------------
make_root b
printf '%s\n' "$FIXTURE" | jq '.claudeMdExcludes = ["/keep/me.md"]' >"$TMP_ROOT/b/claude/settings.json"
make_home h5 .claude-p
render b h5 >/dev/null 2>&1 || bad "render with source exclude exited non-zero"
check 'source exclude kept and HOME contract path added' \
    json_is "$TMP_ROOT/h5/.claude-p/settings.json" \
    ".claudeMdExcludes == [\"/keep/me.md\", \"$TMP_ROOT/h5/.claude/CLAUDE.md\"]"
render b h5 >/dev/null 2>&1 || bad "re-render with source exclude exited non-zero"
check 'rerun does not duplicate the exclude' \
    json_is "$TMP_ROOT/h5/.claude-p/settings.json" '.claudeMdExcludes | length == 2'

# ---------------------------------------------------------------------------
# 7. Failure modes are loud: no jq, no source, bad source
# ---------------------------------------------------------------------------
make_home h6 .claude-p
legacy_links a h6 .claude-p
mkdir -p "$TMP_ROOT/empty-path"
no_jq_rc=0
PATH=$TMP_ROOT/empty-path HOME=$TMP_ROOT/h6 /bin/sh "$TMP_ROOT/a/scripts/render-claude-settings.sh" \
    >"$TMP_ROOT/out7" 2>&1 || no_jq_rc=$?
check 'missing jq exits 2' test "$no_jq_rc" -eq 2
check 'missing jq says so' contains "$TMP_ROOT/out7" 'jq'
check 'missing jq leaves the legacy symlink alone' test -L "$TMP_ROOT/h6/.claude-p/settings.json"

make_root c
rm "$TMP_ROOT/c/claude/settings.json"
make_home h7 .claude-p
no_src_rc=0
render c h7 >"$TMP_ROOT/out7b" 2>&1 || no_src_rc=$?
check 'missing source exits 2' test "$no_src_rc" -eq 2

printf '{ not json\n' >"$TMP_ROOT/c/claude/settings.json"
bad_src_rc=0
render c h7 >"$TMP_ROOT/out7c" 2>&1 || bad_src_rc=$?
check 'invalid source JSON exits 2' test "$bad_src_rc" -eq 2
check 'invalid source writes nothing' test ! -e "$TMP_ROOT/h7/.claude-p/settings.json"

usage_rc=0
render a h1 --bogus >"$TMP_ROOT/out7d" 2>&1 || usage_rc=$?
check 'unknown argument exits 2' test "$usage_rc" -eq 2

# ---------------------------------------------------------------------------
# 8. A HOME with spaces
# ---------------------------------------------------------------------------
make_home 'h 8' .claude .claude-p
render a 'h 8' >/dev/null 2>&1 || bad "render in a HOME with spaces exited non-zero"
check 'HOME with spaces: exclude path keeps the space' \
    json_is "$TMP_ROOT/h 8/.claude-p/settings.json" ".claudeMdExcludes == [\"$TMP_ROOT/h 8/.claude/CLAUDE.md\"]"

# ---------------------------------------------------------------------------
# 9. Install wiring (public layer)
# ---------------------------------------------------------------------------
tilde='~'
check 'install.conf.yaml no longer symlinks ~/.claude-p/settings.json' \
    not_contains "$ROOT/install.conf.yaml" "$tilde/.claude-p/settings.json:"
check 'install.conf.yaml does not symlink ~/.claude-m/settings.json' \
    not_contains "$ROOT/install.conf.yaml" "$tilde/.claude-m/settings.json:"
check 'install.conf.yaml renders the profile settings' \
    contains "$ROOT/install.conf.yaml" 'scripts/render-claude-settings.sh'
check 'install.conf.yaml keeps the plain ~/.claude/settings.json symlink' \
    contains "$ROOT/install.conf.yaml" "$tilde/.claude/settings.json:"

# ---------------------------------------------------------------------------
# 10. context-mode plugin retired (2026-11-09)
# ---------------------------------------------------------------------------
# The plugin was enabled in the tracked settings but installed in none of the
# three Claude config dirs. The tracked source must not enable it, and the
# render must replace a profile file that still carries the key (the render
# overwrites the whole file from the source on every install).
check 'tracked claude/settings.json does not enable context-mode' \
    json_is "$ROOT/claude/settings.json" '(.enabledPlugins // {}) | has("context-mode@context-mode") | not'
check 'tracked claude/settings.json defines no context-mode marketplace' \
    json_is "$ROOT/claude/settings.json" '(.extraKnownMarketplaces // {}) | has("context-mode") | not'
mkdir -p "$TMP_ROOT/real/scripts" "$TMP_ROOT/real/claude"
ln -s "$SCRIPT" "$TMP_ROOT/real/scripts/render-claude-settings.sh"
cp "$ROOT/claude/settings.json" "$TMP_ROOT/real/claude/settings.json"
make_home h10 .claude .claude-p .claude-m .claude-mic
for id in .claude-p .claude-m .claude-mic; do
    jq '.enabledPlugins["context-mode@context-mode"] = true' "$TMP_ROOT/real/claude/settings.json" \
        >"$TMP_ROOT/h10/$id/settings.json"
done
render real h10 >/dev/null 2>&1 || bad "render of the tracked settings exited non-zero"
for id in .claude-p .claude-m .claude-mic; do
    check "$id: a stale context-mode plugin key is removed by the render" \
        json_is "$TMP_ROOT/h10/$id/settings.json" '(.enabledPlugins // {}) | has("context-mode@context-mode") | not'
    check "$id: the other plugin keys survive the render, with rust-analyzer-lsp off by default" \
        json_is "$TMP_ROOT/h10/$id/settings.json" '.enabledPlugins["rust-analyzer-lsp@claude-plugins-official"] == false'
done

# ---------------------------------------------------------------------------
# 11. Per-profile overlay: claude/settings.<profile>.json changes only that profile
# ---------------------------------------------------------------------------
# A choice that must hold for one login only (claude-mic's model) cannot live in
# claude/settings.json: plain `claude` shares that file. An overlay for one
# profile changes that profile; every other target renders as before.
make_root o
make_home h12 .claude .claude-p .claude-mic
legacy_links o h12 .claude
render o h12 >/dev/null 2>&1 || bad "render before the overlay exited non-zero"
printf '{"model":"fable","enabledPlugins":{"beta@market":true}}\n' \
    >"$TMP_ROOT/o/claude/settings.claude-mic.json"
src_before=$(sha256 "$TMP_ROOT/o/claude/settings.json")

if render o h12 --check >"$TMP_ROOT/out11" 2>&1; then
    bad '--check ignored a new overlay'
else
    ok '--check fails when the overlay is not rendered yet'
fi
check '--check marks the overlaid profile stale' contains "$TMP_ROOT/out11" "stale $TMP_ROOT/h12/.claude-mic/settings.json"
check '--check names the overlaid key' contains "$TMP_ROOT/out11" 'differs: model'
check '--check keeps the profile without an overlay current' \
    not_contains "$TMP_ROOT/out11" "stale $TMP_ROOT/h12/.claude-p/settings.json"

render o h12 >"$TMP_ROOT/out11b" 2>"$TMP_ROOT/err11b" || bad "overlay render exited non-zero"
check 'overlay render writes only the overlaid profile' contains "$TMP_ROOT/out11b" 'settings: 1 rendered, 1 unchanged'
check 'overlay value wins in its profile' \
    json_is "$TMP_ROOT/h12/.claude-mic/settings.json" '.model == "fable"'
check 'overlay merges objects and keeps every other source key and value' \
    json_is "$TMP_ROOT/h12/.claude-mic/settings.json" \
    "del(.claudeMdExcludes) == ($FIXTURE | .model = \"fable\" | .enabledPlugins[\"beta@market\"] = true)"
check 'overlaid profile still excludes the HOME contract path' \
    json_is "$TMP_ROOT/h12/.claude-mic/settings.json" ".claudeMdExcludes == [\"$TMP_ROOT/h12/.claude/CLAUDE.md\"]"
check 'overlay never reaches the canonical source' \
    test "$(sha256 "$TMP_ROOT/o/claude/settings.json")" = "$src_before"
check 'plain ~/.claude/settings.json still points at the source' \
    test "$(readlink "$TMP_ROOT/h12/.claude/settings.json")" = "$TMP_ROOT/o/claude/settings.json"
check '--check is clean after the overlay render' render_quiet o h12 --check

# The source value in an overlaid profile is drift; the overlay value in the
# other profile is drift too.
for id in .claude-mic:opus .claude-p:fable; do
    t=$TMP_ROOT/h12/${id%:*}/settings.json
    cp "$t" "$TMP_ROOT/keep.json"
    jq --arg m "${id#*:}" '.model = $m' "$TMP_ROOT/keep.json" >"$t"
    render o h12 --check >"$TMP_ROOT/out11c" 2>&1 || true
    check "--check reports ${id%:*} with model ${id#*:} as stale" contains "$TMP_ROOT/out11c" "stale $t"
    cp "$TMP_ROOT/keep.json" "$t"
done

# "Renders as before" is pinned by bytes written here by hand, not by a second run
# of the renderer: the source's keys in source order, two-space indent, the
# exclude appended. A fresh HOME, so the file is really written.
make_home h15 .claude-p .claude-m .claude-mic
render o h15 >/dev/null 2>&1 || bad "fresh render next to an overlay exited non-zero"
cat >"$TMP_ROOT/p-expected.json" <<EOF
{
  "model": "opus",
  "permissions": {
    "deny": [
      "Bash(rm -rf /)"
    ],
    "defaultMode": "bypassPermissions"
  },
  "enabledPlugins": {
    "alpha@market": true,
    "beta@market": false
  },
  "autoMemoryEnabled": true,
  "claudeMdExcludes": [
    "$TMP_ROOT/h15/.claude/CLAUDE.md"
  ]
}
EOF
for id in .claude-p .claude-m; do
    check "$id: profile without an overlay has exactly the pre-overlay bytes" \
        cmp -s "$TMP_ROOT/h15/$id/settings.json" "$TMP_ROOT/p-expected.json"
done

# A broken overlay is as loud as a broken source, and nothing is written.
make_home h13 .claude-p .claude-mic
for bad_overlay in '{ not json' '["model"]' ''; do
    printf '%s\n' "$bad_overlay" >"$TMP_ROOT/o/claude/settings.claude-mic.json"
    overlay_rc=0
    render o h13 >"$TMP_ROOT/out11d" 2>&1 || overlay_rc=$?
    check "invalid overlay '$bad_overlay' exits 2" test "$overlay_rc" -eq 2
    check "invalid overlay '$bad_overlay' names the overlay" contains "$TMP_ROOT/out11d" 'settings.claude-mic.json'
    check "invalid overlay '$bad_overlay' writes no profile" \
        test ! -e "$TMP_ROOT/h13/.claude-p/settings.json" -a ! -e "$TMP_ROOT/h13/.claude-mic/settings.json"
done

# ---------------------------------------------------------------------------
# 12. The tracked settings (2026-12-22): claude-mic runs Fable, plain claude does not
# ---------------------------------------------------------------------------
mkdir -p "$TMP_ROOT/tracked/scripts"
ln -s "$SCRIPT" "$TMP_ROOT/tracked/scripts/render-claude-settings.sh"
cp -R "$ROOT/claude" "$TMP_ROOT/tracked/claude"
make_home h14 .claude .claude-p .claude-m .claude-mic
render tracked h14 >/dev/null 2>&1 || bad "render of the tracked claude directory exited non-zero"
check 'tracked claude/settings.json keeps plain claude off fable' \
    json_is "$ROOT/claude/settings.json" '.model == "opus"'
check 'tracked claude/settings.json sets Fable 5.2 effort high for every login' \
    json_is "$ROOT/claude/settings.json" '.modelSettings["claude-fable-5-2"] == {effortLevel: "high"}'
check 'tracked render: claude-mic runs fable' \
    json_is "$TMP_ROOT/h14/.claude-mic/settings.json" '.model == "fable"'
for id in .claude-p .claude-m; do
    check "tracked render: ${id#.} runs opus" \
        json_is "$TMP_ROOT/h14/$id/settings.json" '.model == "opus"'
done

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
