#!/usr/bin/env python3
"""Pin the real Google Chrome Beta app where the "Chrome Automation" launcher tile sits (macOS).

The watch browser runs as com.google.Chrome.beta, so the Dock can only show its running dot,
and fronts its window on a click, under a tile of that app. The older tile of the launcher
bundle (at.clemens.chrome-automation) never could. This command replaces that one tile by
the Beta tile at the same index and leaves every other Dock entry as it is.

Run it by hand, once, after `scripts/chrome-automation-watch.sh enable` (./install does not run it):

    scripts/chrome-automation-dock.py plan      show the change, write nothing (default)
    scripts/chrome-automation-dock.py apply     back up the Dock settings, write, restart the Dock once
    scripts/chrome-automation-dock.py restore [BACKUP]
                                                put the launcher tile back in place of the Beta tile

The backup is a full `defaults export com.apple.dock` in ~/.local/state/chrome-automation.
`restore` swaps only that one tile, so Dock changes made after the backup stay. The Beta app is
found the way bin/chrome-automation finds it: CHROME_AUTOMATION_APP, else /Applications, then
~/Applications. Only persistent-apps is written, with `defaults write ... -array`.
"""

import datetime
import os
from pathlib import Path
import plistlib
import shlex
import subprocess
import sys
import time
from urllib.parse import unquote, urlsplit

DOMAIN = "com.apple.dock"
LEGACY_ID = "at.clemens.chrome-automation"
BETA_ID = "com.google.Chrome.beta"
APP_NAME = "Google Chrome Beta.app"
SELF = Path(__file__).resolve()


class Refused(Exception):
    """Nothing was changed, or the message says what to do next."""


def run(*argv):
    return subprocess.run(argv, capture_output=True, text=True)


def state_directory():
    return Path.home() / ".local/state/chrome-automation"


def find_beta():
    named = os.environ.get("CHROME_AUTOMATION_APP")
    home = str(Path.home())
    candidates = [named] if named else [f"/Applications/{APP_NAME}", f"{home}/Applications/{APP_NAME}"]
    for candidate in candidates:
        info = Path(candidate) / "Contents/Info.plist"
        if info.is_file():
            try:
                identifier = plistlib.loads(info.read_bytes()).get("CFBundleIdentifier")
            except Exception as error:  # unreadable, or neither an XML nor a binary plist
                raise Refused(f"cannot read {info}: {error}") from error
            if identifier != BETA_ID:
                raise Refused(f"{candidate} is {identifier!r}, not Chrome Beta ({BETA_ID}); nothing changed.")
            return Path(candidate), identifier
    raise Refused(f"Chrome Beta is not installed: looked for {', '.join(candidates)}; nothing changed. "
                  f"`brew install --cask --appdir=$HOME/Applications google-chrome@beta` installs it.")


def export_settings():
    result = subprocess.run(("defaults", "export", DOMAIN, "-"), capture_output=True)  # bytes: no text decoding
    if result.returncode:
        raise Refused(f"cannot read the Dock settings: {result.stderr.decode(errors='replace').strip()}")
    try:
        settings = plistlib.loads(result.stdout)
    except Exception as error:
        raise Refused(f"the Dock settings are not a property list: {error}") from error
    tiles = settings.get("persistent-apps")
    if not isinstance(tiles, list) or not all(isinstance(tile, dict) for tile in tiles):
        raise Refused("the Dock settings hold no persistent-apps list; nothing changed.")
    return settings


def identifier(tile):
    return tile.get("tile-data", {}).get("bundle-identifier")


def tile_path(tile):
    url = tile.get("tile-data", {}).get("file-data", {}).get("_CFURLString")
    return Path(unquote(urlsplit(url).path)) if isinstance(url, str) and url else None


def beta_tile(app, bundle_id):
    return {
        "GUID": int.from_bytes(os.urandom(4), "big"),
        "tile-type": "file-tile",
        "tile-data": {
            "bundle-identifier": bundle_id,
            "dock-extra": False,
            "file-data": {"_CFURLString": app.as_uri() + "/", "_CFURLStringType": 15},
            "file-label": app.stem,
            "file-type": 41,
            "is-beta": False,
        },
    }


def element(tile):
    """One tile as the XML element `defaults write -array` takes, byte-exact for data and numbers."""
    xml = plistlib.dumps(tile, fmt=plistlib.FMT_XML).decode()
    return xml.split('<plist version="1.0">', 1)[1].rsplit("</plist>", 1)[0].strip()


def decide(tiles, app, bundle_id):
    """('migrate', index) | ('current', index); anything else is refused with a reason."""
    legacy = [i for i, tile in enumerate(tiles) if identifier(tile) == LEGACY_ID]
    beta = [i for i, tile in enumerate(tiles) if identifier(tile) == bundle_id or tile_path(tile) == app]
    if len(legacy) > 1:
        raise Refused(f"{len(legacy)} Dock tiles hold {LEGACY_ID}; the one to replace is unclear. Nothing changed.")
    if legacy and beta:
        raise Refused("the Dock already holds a Chrome Beta tile and the launcher tile; replacing one would "
                      "leave two Beta tiles. Remove one by hand, then run this again. Nothing changed.")
    if len(beta) > 1:
        raise Refused(f"{len(beta)} Dock tiles hold Chrome Beta; nothing changed.")
    if beta:
        tile = tiles[beta[0]]
        # Both: a tile with the right path and another bundle id (or the reverse) keeps the dot detached.
        if tile_path(tile) != app or identifier(tile) != bundle_id:
            raise Refused(f"the Dock tile at position {beta[0] + 1} is {identifier(tile)!r} at {tile_path(tile)}; "
                          f"the tile must be {bundle_id} at {app}, the app the launcher starts. "
                          "Remove that tile by hand (drag it out of the Dock), then run this again. Nothing changed.")
        return "current", beta[0]
    if not legacy:
        raise Refused(f"the Dock holds neither the {LEGACY_ID} tile nor a Chrome Beta tile; "
                      "there is no place to pin it. Nothing changed.")
    return "migrate", legacy[0]


def backup_path():
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    return state_directory() / f"dock-backup-{stamp}-{os.getpid()}.plist"


def write_tiles(tiles, backup, undo):
    """Write persistent-apps and restart the Dock once; on any failure say how to go back."""
    written = run("defaults", "write", DOMAIN, "persistent-apps", "-array", *(element(tile) for tile in tiles))
    if written.returncode:
        raise Refused(f"`defaults write` failed: {written.stderr.strip()} The Dock settings may have changed. "
                      f"The settings before this run are in {backup}; to go back: {undo}")
    if export_settings().get("persistent-apps") != tiles:
        raise Refused(f"the Dock settings do not hold what was written. The settings before this run are in "
                      f"{backup}; to go back: {undo}")
    restarted = run("killall", "Dock")
    if restarted.returncode:
        raise Refused(f"the settings are written but `killall Dock` failed: {restarted.stderr.strip()} "
                      f"Run `killall Dock` yourself. The settings before this run are in {backup}; "
                      f"to go back: {undo}")
    # The Dock fills in what it resolves itself (bookmark data, dates); identity and order stay.
    time.sleep(1.5)
    wanted = [(identifier(tile), tile_path(tile)) for tile in tiles]
    after = [(identifier(tile), tile_path(tile)) for tile in export_settings()["persistent-apps"]]
    if after != wanted:
        raise Refused(f"after the Dock restart the tiles are {after}, not what was written ({wanted}). "
                      f"The settings before this run are in {backup}; to go back: {undo}")


def plan_or_apply(action):
    app, bundle_id = find_beta()
    settings = export_settings()
    tiles = settings["persistent-apps"]
    state, index = decide(tiles, app, bundle_id)
    if state == "current":
        print(f"Already up to date: the Dock tile at position {index + 1} is {app}.")
        return
    replacement = beta_tile(app, bundle_id)
    label = tiles[index].get("tile-data", {}).get("file-label", "?")
    print(f"Replace the tile {label!r} ({LEGACY_ID}) at position {index + 1} of {len(tiles)} "
          f"by {app} ({bundle_id}); no other tile changes.")
    if action == "plan":
        print(f"Backup would be written to {state_directory()}/dock-backup-<time>-<pid>.plist. "
              f"Run `{shlex.join([str(SELF), 'apply'])}` to do it.")
        return
    backup = backup_path()
    backup.parent.mkdir(parents=True, exist_ok=True)
    exported = run("defaults", "export", DOMAIN, str(backup))
    if exported.returncode or not backup.is_file():
        raise Refused(f"cannot back up the Dock settings: {exported.stderr.strip()} Nothing changed.")
    if plistlib.loads(backup.read_bytes()) != settings:
        raise Refused(f"the backup {backup} does not match the Dock settings just read. Nothing changed.")
    print(f"Backup: {backup}")
    undo = shlex.join([sys.executable, str(SELF), "restore", str(backup)])
    write_tiles([*tiles[:index], replacement, *tiles[index + 1:]], backup, undo)
    print(f"Done: the Dock restarted once. To go back: {undo}")


def restore(argument):
    if argument:
        backup = Path(argument)
    else:
        found = sorted(state_directory().glob("dock-backup-*.plist"))
        if not found:
            raise Refused(f"no backup in {state_directory()}; nothing changed.")
        backup = found[-1]
    try:
        saved = plistlib.loads(backup.read_bytes())
    except Exception as error:
        raise Refused(f"cannot read the backup {backup}: {error}; nothing changed.") from error
    originals = [tile for tile in saved.get("persistent-apps", []) if identifier(tile) == LEGACY_ID]
    if len(originals) != 1:
        raise Refused(f"the backup {backup} holds {len(originals)} launcher tiles, not one; nothing changed.")
    app, bundle_id = find_beta()
    current = export_settings()
    tiles = current["persistent-apps"]
    if any(identifier(tile) == LEGACY_ID for tile in tiles):
        raise Refused("the Dock already holds the launcher tile; nothing changed.")
    beta = [i for i, tile in enumerate(tiles) if identifier(tile) == bundle_id or tile_path(tile) == app]
    if len(beta) != 1:
        raise Refused(f"the Dock holds {len(beta)} Chrome Beta tiles, not one, so the place for the launcher "
                      "tile is unclear; nothing changed.")
    print(f"Backup: {backup}\nReplace the tile at position {beta[0] + 1} by the launcher tile; "
          "every other tile stays as it is now.")
    safety = backup_path()
    safety.parent.mkdir(parents=True, exist_ok=True)
    exported = run("defaults", "export", DOMAIN, str(safety))
    if exported.returncode or not safety.is_file():
        raise Refused(f"cannot back up the current Dock settings: {exported.stderr.strip()} Nothing changed.")
    if plistlib.loads(safety.read_bytes()) != current:
        raise Refused(f"the backup {safety} does not match the Dock settings just read. Nothing changed.")
    # The safety backup holds the Beta tile, not the launcher tile: going back from a restore is `apply`.
    undo = shlex.join([sys.executable, str(SELF), "apply"])
    write_tiles([*tiles[:beta[0]], originals[0], *tiles[beta[0] + 1:]], safety, undo)
    print(f"Done: the Dock restarted once. The settings before this restore are in {safety}. "
          f"To pin Chrome Beta again: {undo}")


def main(argv):
    action = argv[0] if argv else "plan"
    if action not in ("plan", "apply", "restore") or len(argv) > (2 if action == "restore" else 1):
        print("Usage: chrome-automation-dock.py [plan|apply|restore [BACKUP]]", file=sys.stderr)
        return 2
    try:
        if run("uname", "-s").stdout.strip() != "Darwin":
            raise Refused("macOS only.")
        if action == "restore":
            restore(argv[1] if len(argv) > 1 else None)
        else:
            plan_or_apply(action)
    except Refused as error:
        print(f"chrome-automation-dock: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
