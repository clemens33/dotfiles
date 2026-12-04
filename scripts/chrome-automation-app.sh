#!/bin/sh
# Make the Dock app "Chrome Automation" run `chrome-automation dock` (macOS):
# the watchable visible mode, never headless.
#
# The app used to start Chrome on port 9222 with a window itself, which activated
# it, so seat calls could then take the owner's focus. Run this once, by hand:
# ./install does not run it. The new bundle is built and signed aside; the
# current one is replaced only after that worked, and is kept as a backup.
#
# Usage: scripts/chrome-automation-app.sh [APP]
set -eu

die() {
    printf 'chrome-automation-app: %s\n' "$1" >&2
    exit 1
}

# A symlink would let a write aimed at a copy reach the live bundle.
no_symlinks() {
    links=$(find "$1" -type l) || die "cannot inspect $1; nothing changed"
    [ -z "$links" ] || die "$1 contains a symlink; nothing changed"
}

[ "$(uname -s)" = Darwin ] || die 'macOS only'
app=${1:-"$HOME/Applications/Chrome Automation.app"}
# A trailing slash would make every test below look through a symlinked bundle.
while [ "$app" != "${app%/}" ]; do app=${app%/}; done
[ ! -L "$app" ] || die "$app is a symlink; name the real bundle"
if [ -e "$app" ]; then
    [ -d "$app" ] || die "$app is not a directory"
    no_symlinks "$app"
fi
state="$HOME/.local/state/chrome-automation"
mkdir -p "$state"
lock="$state/app.lock"
locked=
stage=
backup=

cleanup() {
    # Restore first: no way out of here may leave the Dock path empty.
    if [ -n "$backup" ] && [ ! -e "$app" ]; then
        mv "$backup" "$app" || printf 'chrome-automation-app: restore failed; the previous app is %s\n' "$backup" >&2
    fi
    [ -z "$stage" ] || rm -rf "$stage"
    [ -z "$locked" ] || rmdir "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir "$lock" 2>/dev/null || die "another update holds $lock; remove it only if none runs"
locked=1
stage=$(mktemp -d "$state/stage.XXXXXX")

cat >"$stage/launcher" <<'LAUNCHER'
#!/bin/sh
# Written by scripts/chrome-automation-app.sh. Opening this app is the owner asking to watch.
# A Dock click has no terminal: the outcome goes to dock.log and to a notification,
# which takes no focus.
log="$HOME/.local/state/chrome-automation/dock.log"
mkdir -p "${log%/*}"
out=$("$HOME/.local/bin/chrome-automation" dock 2>&1)
code=$?
printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$out" >>"$log"
osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "Chrome Automation"' \
    -e 'end run' "$out"
exit "$code"
LAUNCHER

if cmp -s "$stage/launcher" "$app/Contents/MacOS/launcher" && codesign --verify "$app" 2>/dev/null; then
    printf 'Already up to date: %s\n' "$app"
    exit 0
fi

new="$stage/bundle.app"
if [ -d "$app" ]; then
    cp -Rp "$app" "$new"
    no_symlinks "$new"
else
    mkdir -p "$new/Contents"
    cat >"$new/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Chrome Automation</string>
  <key>CFBundleDisplayName</key><string>Chrome Automation</string>
  <key>CFBundleIdentifier</key><string>at.clemens.chrome-automation</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>launcher</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
fi
mkdir -p "$new/Contents/MacOS"
# A fresh file and no old seal: the copied signature covers the old launcher.
rm -rf "$new/Contents/_CodeSignature"
rm -f "$new/Contents/MacOS/launcher"
cp "$stage/launcher" "$new/Contents/MacOS/launcher"
chmod 755 "$new/Contents/MacOS/launcher"
codesign --sign - "$new" || die "signing failed; $app is unchanged"
codesign --verify "$new" || die "the new signature does not verify; $app is unchanged"

# From here to the end of the swap a HUP, INT or TERM must not stop half way;
# mv inherits the ignored signals.
trap '' HUP INT TERM
mkdir -p "$(dirname "$app")"
if [ -e "$app" ]; then
    # Not named *.app, so LaunchServices never offers the old launcher again.
    backup=$(mktemp -d "$state/backup-$(date +%Y%m%d-%H%M%S).XXXXXX")/previous-bundle
    mv "$app" "$backup"
fi
# mv into an existing directory would nest the new bundle inside it and succeed.
[ ! -e "$app" ] || die "$app appeared during the update${backup:+; the previous bundle is $backup}"
mv "$new" "$app" || die "could not put the new bundle in place at $app"
cmp -s "$stage/launcher" "$app/Contents/MacOS/launcher" || die "$app does not hold the new launcher"
printf 'Updated: %s\n' "$app"
[ -z "$backup" ] || printf 'Previous bundle: %s\n' "$backup"
