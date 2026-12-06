#!/bin/sh
# Make the Dock app "Chrome Automation" run `chrome-automation dock` (macOS):
# the watchable visible mode, never headless.
#
# The app used to start Chrome on port 9222 with a window itself, which activated
# it, so seat calls could then take the owner's focus. Run this once, by hand:
# ./install does not run it. The new bundle is built and signed aside; the
# current one is replaced only after that worked, and is kept as a backup.
#
# The app wears the icon of the browser it opens (Chrome Beta, whose icon differs from
# the owner's Chrome at a glance). The icon is copied at generation time from the
# installed Google app into this bundle; the Google bundle is only read. The app is
# found the way the launcher finds it: CHROME_AUTOMATION_APP, else /Applications, then
# ~/Applications.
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

# The icon comes first: no icon, no change.
chrome_app=${CHROME_AUTOMATION_APP:-}
if [ -z "$chrome_app" ]; then
    for dir in /Applications "$HOME/Applications"; do
        if [ -f "$dir/Google Chrome Beta.app/Contents/Info.plist" ]; then
            chrome_app="$dir/Google Chrome Beta.app"
            break
        fi
    done
fi
[ -n "$chrome_app" ] && [ -f "$chrome_app/Contents/Info.plist" ] ||
    die "Chrome Beta not found in /Applications or ~/Applications (CHROME_AUTOMATION_APP names another app); nothing changed"
icon_name=$(plutil -extract CFBundleIconFile raw -o - "$chrome_app/Contents/Info.plist" 2>/dev/null) ||
    die "$chrome_app names no CFBundleIconFile; nothing changed"
case $icon_name in
    */* | '') die "$chrome_app names an unusable icon ($icon_name); nothing changed" ;;
    *.icns) ;;
    *) icon_name=$icon_name.icns ;;
esac
icon_src="$chrome_app/Contents/Resources/$icon_name"
[ -f "$icon_src" ] || die "$icon_src does not exist; nothing changed"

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

# A Dock click runs without this shell's environment: a named Chrome app (CHROME_AUTOMATION_APP)
# is written into the launcher, so the icon and the browser it opens stay the same app.
override=
if [ -n "${CHROME_AUTOMATION_APP:-}" ]; then
    quoted=$(printf '%s' "$CHROME_AUTOMATION_APP" | sed "s/'/'\\\\''/g")
    override="CHROME_AUTOMATION_APP='$quoted'
export CHROME_AUTOMATION_APP"
fi
{
    printf '#!/bin/sh\n'
    cat <<'LAUNCHER'
# Written by scripts/chrome-automation-app.sh. Opening this app is the owner asking to watch.
# A Dock click has no terminal: the outcome goes to dock.log and to a notification,
# which takes no focus.
LAUNCHER
    [ -z "$override" ] || printf '%s\n' "$override"
    cat <<'LAUNCHER'
log="$HOME/.local/state/chrome-automation/dock.log"
mkdir -p "${log%/*}"
out=$("$HOME/.local/bin/chrome-automation" dock 2>&1)
code=$?
printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$out" >>"$log"
osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "Chrome Automation"' \
    -e 'end run' "$out"
exit "$code"
LAUNCHER
} >"$stage/launcher"

# The bundle shows the current icon: the plist names it and the bytes are the source's.
icon_current() {
    [ "$(plutil -extract CFBundleIconFile raw -o - "$app/Contents/Info.plist" 2>/dev/null)" = AppIcon ] &&
        cmp -s "$icon_src" "$app/Contents/Resources/AppIcon.icns"
}

if cmp -s "$stage/launcher" "$app/Contents/MacOS/launcher" && icon_current && codesign --verify "$app" 2>/dev/null; then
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
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
fi
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
# Only the icon's bytes: a cp would bring its extended attributes (Finder information, quarantine,
# provenance), and codesign refuses a bundle that carries Finder information. The source stays as it is.
rm -f "$new/Contents/Resources/AppIcon.icns"
cat "$icon_src" >"$new/Contents/Resources/AppIcon.icns" || die "cannot copy $icon_src; $app is unchanged"
# A copied bundle may name another icon (the hand-made one of the first Dock app).
if [ -f "$new/Contents/Info.plist" ]; then
    plutil -replace CFBundleIconFile -string AppIcon "$new/Contents/Info.plist" || die "cannot set the icon in the new bundle; $app is unchanged"
fi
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
