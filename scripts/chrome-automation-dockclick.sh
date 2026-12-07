#!/bin/sh
# Opt-in Dock-click helper for the signed-in watch browser (macOS): a LaunchAgent that runs
# `chrome-automation dockclick`.
#
# Why: the Dock tile is the real Chrome Beta app (scripts/chrome-automation-dock.py). A click on
# it while the watch browser is down starts a plain Chrome Beta on its default profile, without
# the debugging port, and every seat call then refuses. The helper sees that launch (NSWorkspace),
# quits exactly that fresh process and starts the watch browser in its place, in front. It never
# starts Chrome Beta on its own: Cmd+Q on the watch browser stays a quit. README "Dock tile" has
# the states.
#
# Run it by hand: ./install does not run it.
#
#   scripts/chrome-automation-dockclick.sh enable    write the agent (login and now), load it
#   scripts/chrome-automation-dockclick.sh disable   unload it and delete its plist, so it stays
#                                                    off at the next login
#   scripts/chrome-automation-dockclick.sh status    read-only: is it loaded
set -eu

label=at.clemens.chrome-automation-dockclick
action=${1:-status}

die() {
    printf 'chrome-automation-dockclick: %s\n' "$1" >&2
    exit 1
}

[ $# -le 1 ] || die 'usage: chrome-automation-dockclick.sh [enable|disable|status]'
case $action in
    enable | disable | status) ;;
    *) die 'usage: chrome-automation-dockclick.sh [enable|disable|status]' ;;
esac
[ "$(uname -s)" = Darwin ] || die 'macOS only'
[ -n "${HOME:-}" ] || die 'HOME is not set'

# CHROME_AUTOMATION_LAUNCHER names another launcher file (a checkout under test); the agent then runs that one.
launcher=${CHROME_AUTOMATION_LAUNCHER:-$HOME/.local/bin/chrome-automation}
plist="$HOME/Library/LaunchAgents/$label.plist"
log="$HOME/.local/state/chrome-automation/dockclick.log"
domain="gui/$(id -u)"
target="$domain/$label"

case $action in
    status)
        if [ -f "$plist" ]; then printf 'plist: %s\n' "$plist"; else printf 'plist: none (not enabled)\n'; fi
        if out=$(launchctl print "$target" 2>&1); then
            printf 'loaded: %s\n' "$target"
            printf '%s\n' "$out" | grep -E '^[[:space:]]*(state|pid|last exit code) =' || true
        else
            printf 'not loaded\n'
            exit 1
        fi
        ;;

    enable)
        [ -x "$launcher" ] || die "$launcher is missing or not executable; run ./install first. Nothing changed."
        mkdir -p "${plist%/*}" "${log%/*}"
        stage=$(mktemp "${plist%/*}/.$label.XXXXXX") || die 'cannot create a temporary file; nothing changed'
        previous=
        trap '[ -z "$stage" ] || rm -f "$stage"; [ -z "$previous" ] || rm -f "$previous"' EXIT
        python3 - "$launcher" "$log" "$label" "$stage" "${CHROME_AUTOMATION_APP:-}" <<'PY' || die 'cannot write the agent plist; nothing changed'
import plistlib
import sys

launcher, log, label, out, app = sys.argv[1:]
agent = {
    "Label": label,
    "ProgramArguments": [launcher, "dockclick"],
    "RunAtLoad": True,
    # The helper ends only when its launch observer ends or it crashes: launchd starts it again
    # after the throttle. bootout (disable) ends it for good.
    "KeepAlive": True,
    "ThrottleInterval": 10,
    "LimitLoadToSessionType": "Aqua",
    "ProcessType": "Background",
    "EnvironmentVariables": {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin"},
    "StandardOutPath": log,
    "StandardErrorPath": log,
}
if app:
    # The launcher and this agent must pick the same Beta app: a named one travels into the agent.
    agent["EnvironmentVariables"]["CHROME_AUTOMATION_APP"] = app
with open(out, "wb") as handle:
    plistlib.dump(agent, handle)
PY
        plutil -lint "$stage" >/dev/null || die 'the generated plist does not lint; nothing changed'
        if [ -f "$plist" ]; then
            if cmp -s "$stage" "$plist" && launchctl print "$target" >/dev/null 2>&1; then
                printf 'Already enabled and loaded with this configuration: %s (nothing reloaded).\n' "$plist"
                exit 0
            fi
            previous=$(mktemp "${plist%/*}/.$label.previous.XXXXXX")
            cp "$plist" "$previous"
        fi
        mv "$stage" "$plist"
        stage=
        launchctl bootout "$target" 2>/dev/null || true
        if ! launchctl bootstrap "$domain" "$plist"; then
            # Put back what was there, and load it again: bootout may have unloaded a working agent.
            if [ -n "$previous" ]; then
                mv "$previous" "$plist"
                previous=
                if launchctl bootstrap "$domain" "$plist"; then
                    die "launchctl bootstrap failed; the previous agent plist is back and loaded again."
                fi
                die "launchctl bootstrap failed, and the previous plist did not load either; it is back at $plist. Try: launchctl bootstrap $domain $plist"
            fi
            rm -f "$plist"
            die "launchctl bootstrap failed; no agent plist was left and nothing is loaded."
        fi
        printf 'Enabled: %s\nLoaded as %s. Log: %s\n' "$plist" "$target" "$log"
        printf 'Undo with: %s disable\n' "$0"
        ;;

    disable)
        launchctl bootout "$target" 2>/dev/null || true
        if launchctl print "$target" >/dev/null 2>&1; then
            die "$target is still loaded; its plist stays. Run: launchctl bootout $target"
        fi
        rm -f "$plist"
        printf 'Disabled: %s unloaded and %s deleted; it stays off at the next login.\n' "$label" "$plist"
        ;;
esac
