#!/bin/sh
# Contract for scripts/chrome-automation-app.sh, offline: uname, codesign, plutil and
# osascript are stubs, HOME is a throwaway directory, nothing is launched.
#
# Requirement: opening the Dock app only runs `chrome-automation dock`, and its
# outcome reaches the owner through dock.log and a notification, never a modal
# dialog; a failed signing leaves the current app as it was; the replaced app is
# kept; the app wears the icon of the Chrome app it opens, copied from it; a named
# Chrome app travels inside the generated launcher; a missing Chrome app or icon
# changes nothing.
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)
SCRIPT=$ROOT/scripts/chrome-automation-app.sh
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-chrome-app.XXXXXX")
trap 'rm -rf "$TMP_ROOT"' EXIT
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

STUB=$TMP_ROOT/bin
mkdir -p "$STUB"
cat >"$STUB/uname" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_PLATFORM:-Darwin}"
EOF
cat >"$STUB/codesign" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_LOG"
case "$1" in
    --sign)
        [ -z "${FAIL_SIGN:-}" ] || exit 1
        # The real codesign refuses a bundle with Finder information ("detritus"); so does this stub.
        if ! command -v xattr >/dev/null 2>&1 || [ -z "$(xattr -lr "$3" 2>/dev/null | grep -F com.apple.FinderInfo)" ]; then :; else
            echo "$3: resource fork, Finder information, or similar detritus not allowed" >&2
            exit 1
        fi
        mkdir -p "$3/Contents/_CodeSignature" ;;
    --verify) [ -z "${FAIL_VERIFY:-}" ] || exit 1 ;;
    *) exit 2 ;;
esac
EOF
# plutil for the two calls the script makes: -extract KEY raw -o - FILE and
# -replace KEY -string VALUE FILE. Python's plistlib stands in for the real tool.
cat >"$STUB/plutil" <<'EOF'
#!/bin/sh
exec python3 - "$@" <<'PY'
import plistlib
import sys

args = sys.argv[1:]
path = args[-1]
try:
    with open(path, 'rb') as handle:
        data = plistlib.load(handle)
    if args[0] == '-extract':
        print(data[args[1]])
    elif args[0] == '-replace':
        data[args[1]] = args[3]
        with open(path, 'wb') as handle:
            plistlib.dump(data, handle)
    else:
        sys.exit(2)
except (OSError, KeyError, ValueError):
    sys.exit(1)
PY
EOF
cat >"$STUB/osascript" <<'EOF'
#!/bin/sh
printf 'osascript: %s\n' "$*" >>"$STUB_LOG"
EOF
chmod +x "$STUB"/*

HOME=$TMP_ROOT/home
export HOME STUB_LOG="$TMP_ROOT/log" PATH="$STUB:$PATH"
APP="$HOME/Applications/Chrome Automation.app"
# The Chrome app the Dock app opens. It lives outside HOME, which old_app wipes.
CHROME_AUTOMATION_APP="$TMP_ROOT/Google Chrome Beta's.app"
export CHROME_AUTOMATION_APP
mkdir -p "$CHROME_AUTOMATION_APP/Contents/Resources"
cat >"$CHROME_AUTOMATION_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.google.Chrome.beta</string>
  <key>CFBundleIconFile</key><string>app.icns</string>
</dict></plist>
PLIST
printf 'beta icon\n' >"$CHROME_AUTOMATION_APP/Contents/Resources/app.icns"
chrome_snapshot() {
    (cd "$CHROME_AUTOMATION_APP" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s ' "$f"; cksum <"$f"; done)
}
# Chrome's own icon carries Finder information (as the installed Beta icon does); the generator must copy the bytes only,
# and leave the source as it is.
if command -v xattr >/dev/null 2>&1; then
    xattr -wx com.apple.FinderInfo 5445585400000000000000000000000000000000000000000000000000000000 "$CHROME_AUTOMATION_APP/Contents/Resources/app.icns"
fi
CHROME_BEFORE=$(chrome_snapshot)
# shellcheck disable=SC2016 # the fixture launcher keeps a literal $HOME
OLD='#!/bin/sh
exec open -na "Google Chrome" --args --remote-debugging-port=9222 --user-data-dir="$HOME/.chrome-automation"'

old_app() {
    rm -rf "$HOME"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/_CodeSignature"
    printf '%s\n' "$OLD" >"$APP/Contents/MacOS/launcher"
    printf 'icon\n' >"$APP/Contents/Resources/robot.icns"
    printf '<plist version="1.0"><dict><key>CFBundleIconFile</key><string>robot</string></dict></plist>\n' \
        >"$APP/Contents/Info.plist"
    printf 'old seal\n' >"$APP/Contents/_CodeSignature/CodeResources"
    : >"$STUB_LOG"
}

snapshot() {
    (cd "$APP" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do printf '%s ' "$f"; cksum <"$f"; done)
}

leftovers() {
    find "$HOME/.local/state/chrome-automation" -name 'stage.*' 2>/dev/null
}

for failure in FAIL_SIGN FAIL_VERIFY; do
    old_app
    before=$(snapshot)
    if env "$failure=1" sh "$SCRIPT" >/dev/null 2>&1; then fail "$failure: reported success"; fi
    [ "$(snapshot)" = "$before" ] || fail "$failure: the current app changed"
    [ -z "$(leftovers)" ] || fail "$failure: a staging directory remains"
    if grep -Fq -- "$APP" "$STUB_LOG"; then fail "$failure: codesign touched the live app"; fi
done

old_app
sh "$SCRIPT" >/dev/null || fail 'update failed'
# shellcheck disable=SC2016 # matched literally
grep -Fq '"$HOME/.local/bin/chrome-automation" dock' "$APP/Contents/MacOS/launcher" ||
    fail 'the new launcher does not run chrome-automation dock'
if grep -Eq 'remote-debugging|open -' "$APP/Contents/MacOS/launcher"; then
    fail 'the new launcher still starts Chrome itself'
fi
[ -x "$APP/Contents/MacOS/launcher" ] || fail 'the launcher is not executable'
[ -f "$APP/Contents/Resources/robot.icns" ] || fail 'the old icon file was removed'
[ "$(cat "$APP/Contents/Resources/AppIcon.icns")" = 'beta icon' ] || fail 'the Chrome icon was not copied'
[ "$(plutil -extract CFBundleIconFile raw -o - "$APP/Contents/Info.plist")" = AppIcon ] ||
    fail 'the plist still names the old icon'
[ "$(chrome_snapshot)" = "$CHROME_BEFORE" ] || fail 'the Chrome app was written to'
if command -v xattr >/dev/null 2>&1; then
    xattr -p com.apple.FinderInfo "$CHROME_AUTOMATION_APP/Contents/Resources/app.icns" >/dev/null 2>&1 ||
        fail 'the Chrome icon lost its metadata'
    [ -z "$(xattr -lr "$APP" | grep -F com.apple.FinderInfo)" ] || fail 'the Finder information reached the Dock app'
fi
[ ! -f "$APP/Contents/_CodeSignature/CodeResources" ] || fail 'the old seal was kept'
backup=$(find "$HOME/.local/state/chrome-automation" -path '*/previous-bundle/Contents/MacOS/launcher')
[ "$(cat "$backup")" = "$OLD" ] || fail 'the previous app was not kept'
[ -z "$(find "$HOME/.local/state/chrome-automation" -name '*.app')" ] || fail 'a backup is still an .app'
[ -z "$(leftovers)" ] || fail 'a staging directory remains'

# A second run changes nothing and signs nothing.
before=$(snapshot)
: >"$STUB_LOG"
sh "$SCRIPT" >/dev/null || fail 'the second run failed'
[ "$(snapshot)" = "$before" ] || fail 'the second run changed the app'
if grep -q -- '--sign' "$STUB_LOG"; then fail 'the second run signed again'; fi

# A new Chrome icon, and nothing else, changes the app and signs it again.
printf 'new beta icon\n' >"$CHROME_AUTOMATION_APP/Contents/Resources/app.icns"
: >"$STUB_LOG"
sh "$SCRIPT" >/dev/null || fail 'the icon-only update failed'
[ "$(cat "$APP/Contents/Resources/AppIcon.icns")" = 'new beta icon' ] || fail 'the new icon was not installed'
grep -q -- '--sign' "$STUB_LOG" || fail 'the icon-only update did not sign'

# Without a named app the launcher names none: the default Chrome Beta is found at run time.
mv "$CHROME_AUTOMATION_APP" "$HOME/Applications/Google Chrome Beta.app"
env -u CHROME_AUTOMATION_APP sh "$SCRIPT" >/dev/null || fail 'the default Chrome Beta was not found in ~/Applications'
if grep -q 'CHROME_AUTOMATION_APP' "$APP/Contents/MacOS/launcher"; then fail 'a stale override stays in the launcher'; fi
mv "$HOME/Applications/Google Chrome Beta.app" "$CHROME_AUTOMATION_APP"
sh "$SCRIPT" >/dev/null || fail 'naming the app again failed'

# No Chrome app, or an app without its icon file: refused before anything changes.
before=$(snapshot)
saved=$CHROME_AUTOMATION_APP
CHROME_AUTOMATION_APP=$TMP_ROOT/Nowhere.app
if sh "$SCRIPT" >/dev/null 2>&1; then fail 'missing Chrome app: reported success'; fi
[ "$(snapshot)" = "$before" ] || fail 'missing Chrome app: the app changed'
CHROME_AUTOMATION_APP=$saved
mv "$saved/Contents/Resources/app.icns" "$TMP_ROOT/app.icns.moved"
if sh "$SCRIPT" >/dev/null 2>&1; then fail 'missing icon file: reported success'; fi
[ "$(snapshot)" = "$before" ] || fail 'missing icon file: the app changed'
mv "$TMP_ROOT/app.icns.moved" "$saved/Contents/Resources/app.icns"
[ -z "$(leftovers)" ] || fail 'a staging directory remains after a refusal'

# A Dock click has no terminal behind it: success and failure both reach the owner.
mkdir -p "$HOME/.local/bin"
log="$HOME/.local/state/chrome-automation/dock.log"
for code in 0 7; do
    printf '#!/bin/sh\necho "args=$*"\necho "app=${CHROME_AUTOMATION_APP:-unset}"\necho "second line $((1000 + %s))" >&2\nexit %s\n' \
        "$code" "$code" >"$HOME/.local/bin/chrome-automation"
    chmod +x "$HOME/.local/bin/chrome-automation"
    : >"$STUB_LOG"
    rc=0
    env -u CHROME_AUTOMATION_APP sh "$APP/Contents/MacOS/launcher" || rc=$?
    [ "$rc" = "$code" ] || fail "exit $code: the app returned $rc"
    grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} args=dock$' "$log" || fail "exit $code: no stamped log line"
    grep -Fq "second line $((1000 + code))" "$log" || fail "exit $code: stderr is missing from the log"
    # A Dock click has no terminal: the named Chrome app (an apostrophe in its path included) must
    # reach chrome-automation from the generated launcher alone.
    grep -Fq "app=$CHROME_AUTOMATION_APP" "$log" || fail "exit $code: the launcher did not pass the named Chrome app on"
    grep -Fq 'display notification (item 1 of argv) with title "Chrome Automation"' "$STUB_LOG" ||
        fail "exit $code: no notification"
    grep -Fq "end run args=dock" "$STUB_LOG" || fail "exit $code: the output is not the notification argument"
    if grep -Eq 'display alert|display dialog|activate' "$STUB_LOG"; then fail "exit $code: a modal or activating notice"; fi
done
[ "$(grep -c 'args=dock' "$log")" = 2 ] || fail 'the log was not appended to'

old_app
rm -rf "$APP"
sh "$SCRIPT" >/dev/null || fail 'creating a missing app failed'
grep -Fq '<string>launcher</string>' "$APP/Contents/Info.plist" || fail 'the created app names no launcher'

old_app
before=$(snapshot)
if FAKE_PLATFORM=Linux sh "$SCRIPT" >/dev/null 2>&1; then fail 'ran outside macOS'; fi
[ "$(snapshot)" = "$before" ] || fail 'changed the app outside macOS'

# A symlink in or at the bundle would let staging write into the live app.
for link in bundle contents; do
    old_app
    case $link in
        bundle)
            mv "$APP" "$HOME/Applications/real.app"
            ln -s "$HOME/Applications/real.app" "$APP"
            real=$HOME/Applications/real.app/Contents/MacOS/launcher ;;
        contents)
            mv "$APP/Contents" "$HOME/Applications/real-contents"
            ln -s "$HOME/Applications/real-contents" "$APP/Contents"
            real=$HOME/Applications/real-contents/MacOS/launcher ;;
    esac
    for failure in FAIL_SIGN NONE; do
        if env "$failure=1" sh "$SCRIPT" >/dev/null 2>&1; then fail "symlinked $link ($failure): accepted"; fi
        [ "$(cat "$real")" = "$OLD" ] || fail "symlinked $link ($failure): the live launcher changed"
    done
done

old_app
mv "$APP" "$HOME/Applications/real.app"
ln -s "$HOME/Applications/real.app" "$APP"
if sh "$SCRIPT" "$APP//" >/dev/null 2>&1; then fail 'symlinked bundle behind slashes: accepted'; fi
[ "$(cat "$HOME/Applications/real.app/Contents/MacOS/launcher")" = "$OLD" ] ||
    fail 'symlinked bundle behind slashes: the live launcher changed'
[ -L "$APP" ] || fail 'symlinked bundle behind slashes: the link was moved'

old_app
mkdir -p "$HOME/.local/state/chrome-automation/app.lock"
before=$(snapshot)
if sh "$SCRIPT" >/dev/null 2>&1; then fail 'ran beside another update'; fi
[ "$(snapshot)" = "$before" ] || fail 'a refused concurrent run changed the app'
[ -d "$HOME/.local/state/chrome-automation/app.lock" ] || fail 'removed a lock it did not take'

# mv stub: after the old bundle left its place, interrupt the script or recreate the path.
cat >"$STUB/mv" <<'EOF'
#!/bin/sh
/bin/mv "$@" || exit 1
case "$2" in
    */previous-bundle)
        [ -z "${TERM_AFTER_BACKUP:-}" ] || kill -TERM "$PPID"
        [ -z "${RECREATE_AFTER_BACKUP:-}" ] || mkdir -p "$1/Contents" ;;
esac
EOF
chmod +x "$STUB/mv"

old_app
TERM_AFTER_BACKUP=1 sh "$SCRIPT" >/dev/null 2>&1 || :
[ -f "$APP/Contents/MacOS/launcher" ] || fail 'a TERM between the two moves left the Dock path empty'
[ -z "$(leftovers)" ] || fail 'a staging directory remains after TERM'
[ ! -d "$HOME/.local/state/chrome-automation/app.lock" ] || fail 'the lock remains after TERM'

old_app
if RECREATE_AFTER_BACKUP=1 sh "$SCRIPT" >/dev/null 2>&1; then fail 'reported success although the path was taken'; fi
[ ! -e "$APP/bundle.app" ] || fail 'nested the new bundle inside the target'
rm -f "$STUB/mv"

printf 'PASS: Chrome Automation app update, failure safety and Dock delegation\n'
