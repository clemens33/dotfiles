#!/bin/sh
# Offline macOS acceptance: fake the OS process table, signals, LaunchServices
# and signing. The only bundles and profile paths are in the temporary HOME.
set -eu

ROOT=${1:-$(CDPATH='' cd -- "$(dirname "$0")/.." && pwd -P)}
python3 - "$ROOT" <<'PY'
import fcntl
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
launcher = root / 'bin/chrome-automation'
headless = root / 'bin/chrome-headless'
generator = root / 'scripts/chrome-automation-app.sh'
stable = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
system_beta = '/Applications/Google Chrome Beta.app'
pid = 4200001
dev_pid = 4200002

stub = rf'''#!{sys.executable}
import json, os, plistlib, sys
from pathlib import Path
name = Path(sys.argv[0]).name
argv = sys.argv[1:]
home = Path(os.environ["HOME"])
if name == 'uname':
    print('Darwin')
elif name == 'ps':
    print((home / 'processes').read_text())
elif name == 'lsof':
    port = next(arg.removeprefix('-iTCP:') for arg in argv if arg.startswith('-iTCP:'))
    owner = json.loads((home / 'listeners').read_text()).get(port)
    if not owner:
        sys.exit(1)
    print(owner)
elif name == 'curl':
    pass
elif name == 'open':
    with (home / 'calls').open('a') as log:
        log.write(json.dumps(['open', *argv]) + '\n')
    sys.exit(9)
elif name == 'codesign':
    if '--sign' in argv:
        with (home / 'calls').open('a') as log:
            log.write(json.dumps(['sign', argv[-1]]) + '\n')
elif name == 'plutil':
    path = Path(argv[-1])
    try:
        data = plistlib.loads(path.read_bytes())
        if argv[0] == '-extract':
            print(data[argv[1]])
        elif argv[0] in ('-insert', '-replace'):
            if argv[0] == '-insert' and argv[1] in data:
                sys.exit(1)
            data[argv[1]] = argv[3]
            path.write_bytes(plistlib.dumps(data))
        else:
            sys.exit(2)
    except (OSError, KeyError, ValueError):
        sys.exit(1)
'''

site = r'''
import builtins, ctypes, io, json, os, sys
from pathlib import Path

home = Path(os.environ['HOME'])
system_beta = '/Applications/Google Chrome Beta.app'

def redirect_system_bundle(function):
    """Map only the fixed system app path into the fixture; leave browser paths in argv intact."""
    def wrapped(path, *args, **kwargs):
        if not isinstance(path, int):
            name = os.fspath(path)
            if isinstance(name, str) and (name == system_beta or name.startswith(system_beta + '/')):
                path = str(home / 'system-beta') + name[len(system_beta):]
        return function(path, *args, **kwargs)
    return wrapped

builtins.open = redirect_system_bundle(builtins.open)
io.open = redirect_system_bundle(io.open)
os.stat = redirect_system_bundle(os.stat)
os.lstat = redirect_system_bundle(os.lstat)
os.access = redirect_system_bundle(os.access)

def kill(pid, number):
    with (home / 'calls').open('a') as log:
        log.write(json.dumps(['kill', pid, number]) + '\n')
    path = home / 'processes'
    path.write_text('\n'.join(line for line in path.read_text().splitlines() if not line.startswith(f'{pid} ')))

class Kernel:
    def sysctl(self, name, namelen, buffer, size, new, newlen):
        record = json.loads((home / 'kernel').read_text()).get(str(name[2]))
        if record is None:
            return -1
        executable, argv = record
        payload = b''.join((
            len(argv).to_bytes(4, sys.byteorder),
            os.fsencode(executable), b'\0\0',
            *(os.fsencode(arg) + b'\0' for arg in argv),
            b'HOME=/nowhere\0',
        ))
        ctypes.memmove(buffer, payload, len(payload))
        size._obj.value = len(payload)
        return 0

os.kill = kill
real_cdll = ctypes.CDLL
ctypes.CDLL = lambda name, *args, **kwargs: Kernel() if name is None else real_cdll(name, *args, **kwargs)
'''

with tempfile.TemporaryDirectory(prefix='chrome-identity-') as scratch:
    home = Path(scratch)
    commands = home / 'bin'
    commands.mkdir()
    for name in ('uname', 'ps', 'lsof', 'curl', 'open', 'codesign', 'plutil'):
        command = commands / name
        command.write_text(stub)
        command.chmod(0o700)
    (home / 'sitecustomize.py').write_text(site)
    env = dict(os.environ)
    for name in ('AE_SESSION', 'CLAUDECODE', 'CHROME_AUTOMATION_MODE', 'PYTHONNOUSERSITE'):
        env.pop(name, None)
    app = home / 'Applications' / 'Renamed Google Chrome Beta.app'
    dev = home / 'Applications/Google Chrome Dev.app'
    env.update(HOME=str(home), PATH=f"{commands}{os.pathsep}{os.environ['PATH']}",
               PYTHONPATH=str(home), PYTHONDONTWRITEBYTECODE='1',
               CHROME_AUTOMATION_APP=str(app), CHROME_AUTOMATION_TIMEOUT='0.5')

    source = app / 'Contents'
    executable = source / 'MacOS' / 'Google Chrome Beta'
    source_icon = source / 'Resources' / 'BetaBadge.icns'
    executable.parent.mkdir(parents=True)
    source_icon.parent.mkdir()
    executable.touch(mode=0o755)
    source_info = source / 'Info.plist'
    source_info.write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.google.Chrome.beta',
        'CFBundleExecutable': executable.name,
        'CFBundleIconFile': 'BetaBadge',
    }))
    source_icon.write_bytes(b'First channel icon fixture\n')
    dev_executable = dev / 'Contents/MacOS/Google Chrome Dev'
    dev_executable.parent.mkdir(parents=True)
    dev_executable.touch(mode=0o755)
    (dev / 'Contents/Info.plist').write_bytes(plistlib.dumps({
        'CFBundleIdentifier': 'com.google.Chrome.dev',
        'CFBundleExecutable': dev_executable.name,
    }))

    profile = f'--user-data-dir={home}/.chrome-automation'
    port = '--remote-debugging-port=9222'
    flags = [profile, port, '--no-startup-window']
    dev_profile = f'--user-data-dir={home}/.chrome-automation-headless'
    dev_port = '--remote-debugging-port=9223'
    dev_flags = [dev_profile, dev_port, '--headless=new', '--use-mock-keychain']

    def fixture(ps='', records=None, listeners=None):
        (home / 'processes').write_text(ps)
        (home / 'kernel').write_text(json.dumps(records or {}))
        (home / 'listeners').write_text(json.dumps(listeners or {}))
        # The keep-alive pause is host state too: an earlier `stop` of the watch browser must not leak in.
        (home / '.local/state/chrome-automation/paused').unlink(missing_ok=True)

    def invoke(*args, environment=env):
        (home / 'calls').write_text('')
        result = subprocess.run(args, env=environment, capture_output=True, text=True, timeout=10)
        calls = [json.loads(line) for line in (home / 'calls').read_text().splitlines()]
        return result, calls

    failures = []

    def check(condition, message):
        if not condition:
            failures.append(message)

    def opening_call(calls, app_path, switches, required):
        if not calls or calls[0][0] != 'open':
            return False
        command = calls[0][1:]
        if '--args' not in command:
            return False
        boundary = command.index('--args')
        opening, browser_args = command[:boundary], command[boundary + 1:]
        switch_letters = ''.join(arg[1:] for arg in opening if arg.startswith('-'))
        return (opening.count(str(app_path)) == 1 and set(switches) <= set(switch_letters)
                and all(arg in browser_args for arg in required))

    # Both default locations are fixtures. The system path is redirected for
    # launcher metadata reads so the test cannot depend on the host's Chrome.
    system_fixture = home / 'system-beta'
    home_beta = home / 'Applications/Google Chrome Beta.app'
    shutil.copytree(app, system_fixture)
    shutil.copytree(app, home_beta)
    automatic = dict(env)
    del automatic['CHROME_AUTOMATION_APP']
    fixture()
    _, calls = invoke(launcher, 'start', environment=automatic)
    check(bool(calls) and system_beta in calls[0],
          f'default location: system Beta must win when both copies exist: {calls}')
    _, calls = invoke(launcher, 'start')
    check(bool(calls) and str(app) in calls[0],
          f'configured location: override must win when both defaults exist: {calls}')
    missing_override = home / 'Missing Override.app'
    result, calls = invoke(launcher, 'start', environment=dict(env, CHROME_AUTOMATION_APP=str(missing_override)))
    check(result.returncode == 1 and str(missing_override) in result.stderr and not calls,
          f'missing override: selected a default or gave no useful error: {calls}, {result.stderr}')
    shutil.rmtree(system_fixture)
    _, calls = invoke(launcher, 'start', environment=automatic)
    check(bool(calls) and str(home_beta) in calls[0],
          f'default location: HOME Beta must work when the system app is missing: {calls}')
    shutil.rmtree(home_beta)
    result, calls = invoke(launcher, 'start', environment=automatic)
    check(result.returncode == 1 and not calls and
          all(value in result.stderr for value in (system_beta, str(home_beta), 'google-chrome@beta')),
          f'missing defaults: expected an install hint and both paths without opening: {calls}, {result.stderr}')

    # A normal Stable process never holds the automation profile. The launcher
    # should reach open while leaving that process entirely alone.
    fixture(f'{pid} {stable} --user-data-dir={home}/regular-profile')
    for mode, option_flags, args in (
        ('start', 'ng', [profile, port, '--no-startup-window']),
        ('visible', 'ng', [profile, port, '--no-startup-window']),
        ('headless', 'ng', [profile, port, '--headless=new']),
        ('dock', 'ng', [profile, port, '--no-startup-window']),
        ('signin', 'nW', [profile]),
    ):
        result, calls = invoke(launcher, mode)
        check(opening_call(calls, app, option_flags, args),
              f'{mode}: expected the selected app path, launch flags and browser arguments: {calls}, {result.stderr}')
        if not calls or calls[0][0] != 'open':
            continue
        check(mode != 'signin' or not any(arg.startswith('--remote-debugging') for arg in calls[0]),
              'signin: enabled remote debugging')
        check(not any('--use-mock-keychain' in call for call in calls),
              f'{mode}: disabled real Keychain access for signed-in Chrome')
        check(not any(call[0] == 'kill' for call in calls), f'{mode}: signalled a normal browser')

    # A previous Stable instance without a debugging listener still owns the
    # automation profile. Test without a port owner so lsof cannot mask a miss.
    for holder in (stable, str(home / 'Previous Chrome.app/Contents/MacOS/Google Chrome Beta')):
        fixture(f'{pid} {holder} {profile}')
        result, calls = invoke(launcher, 'start')
        check(result.returncode == 1 and str(pid) in result.stderr and not calls,
              f'foreign profile holder {holder}: expected refusal before opening: {calls}, {result.stderr}')
        result, calls = invoke(launcher, 'stop')
        check(result.returncode == 1 and str(pid) in result.stderr and not calls,
              f'foreign profile holder {holder}: expected refusal without signalling: {calls}, {result.stderr}')

    shown = ' '.join((str(pid), str(executable), *flags))
    argv = [str(executable), *flags]
    fixture(shown, {pid: (str(executable), argv)}, {'9222': str(pid)})
    result, calls = invoke(launcher, 'status')
    check(result.returncode == 0 and f'visible (pid {pid}), port 9222 ready' in result.stdout and not calls,
          f'status: failed to identify the configured executable: {result.stdout} {result.stderr}')
    result, calls = invoke(launcher, 'stop')
    check(result.returncode == 0 and calls == [['kill', pid, 15]],
          f'stop: failed to stop the kernel-confirmed executable: {calls}, {result.stderr}')
    fixture(shown, {pid: (stable, argv)})
    result, calls = invoke(launcher, 'stop')
    check(result.returncode == 1 and not calls,
          f'stop: trusted listing instead of mismatched kernel executable: {calls}, {result.stderr}')

    if not headless.is_file():
        failures.append('missing bin/chrome-headless entry point')
    else:
        # Exercise argv[0] through the installed entry point's extra symlink.
        commands.joinpath('chrome-headless').symlink_to(headless)
        agent = dict(env, AE_SESSION='offline-fixture')
        agent.pop('CHROME_HEADLESS_APP', None)
        fake_dev = home / 'Renamed Dev.app'
        shutil.copytree(dev, fake_dev)
        fixture()
        result, calls = invoke(launcher, 'start', environment=agent)
        check(result.returncode == 1 and not calls, 'agent started visible, signed-in Chrome')
        for selected, launch_env in ((dev, agent), (fake_dev, dict(agent, CHROME_HEADLESS_APP=str(fake_dev)))):
            _, calls = invoke('chrome-headless', 'start', environment=launch_env)
            check(opening_call(calls, selected, 'ng', dev_flags),
                  f'headless start: expected Dev and its own profile, port and keychain flags: {calls}')
        for mode in ('visible', 'dock', 'signin'):
            result, calls = invoke('chrome-headless', mode, environment=agent)
            check(result.returncode != 0 and not calls, f'headless accepted unsupported mode {mode}')

        dev_argv = [str(dev_executable), *dev_flags]
        dev_line = ' '.join((str(dev_pid), *dev_argv))
        both = f'{shown}\n{dev_line}'
        records = {pid: (str(executable), argv), dev_pid: (str(dev_executable), dev_argv)}
        listeners = {'9222': str(pid), '9223': str(dev_pid)}
        beta_command, dev_command = launcher, 'chrome-headless'
        beta_status = f'visible (pid {pid}), port 9222 ready'
        dev_status = f'headless (pid {dev_pid}), port 9223 ready'
        for command, other, own_pid, expected, other_status in (
            (beta_command, dev_command, pid, beta_status, dev_status),
            (dev_command, beta_command, dev_pid, dev_status, beta_status),
        ):
            fixture(both, records, listeners)
            result, calls = invoke(command, 'status', environment=agent)
            check(result.returncode == 0 and result.stdout.strip() == expected and not calls,
                  f'{command}: identified the wrong instance or listener: {result.stdout} {result.stderr}')
            result, calls = invoke(command, 'stop', environment=agent)
            check(result.returncode == 0 and calls == [['kill', own_pid, 15]],
                  f'{command}: did not stop only its own kernel-confirmed process: {calls}, {result.stderr}')
            result, calls = invoke(other, 'status', environment=agent)
            check(result.returncode == 0 and result.stdout.strip() == other_status and not calls,
                  f'{other}: the other stop changed this role: {result.stdout} {result.stderr}')

        former_executable = '/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary'
        former_argv = [former_executable, *dev_flags]
        former_line = ' '.join((str(dev_pid), *former_argv))
        fixture(former_line, {dev_pid: (former_executable, former_argv)})
        for mode in ('start', 'stop'):
            result, calls = invoke(dev_command, mode, environment=agent)
            check(result.returncode == 1 and str(dev_pid) in result.stderr and not calls,
                  f'headless {mode}: expected refusal of a former Canary holder without opening or signalling: '
                  f'{calls}, {result.stderr}')

        lock_dir = home / '.local/state/chrome-automation'
        fixture()
        for lock, locked, independent, selected, required in (
            ('lock', beta_command, dev_command, dev, dev_flags),
            ('lock-headless', dev_command, beta_command, app, flags),
        ):
            with (lock_dir / lock).open('a+') as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                result, calls = invoke(locked, 'start')
                check(result.returncode == 1 and not calls, f'{locked}: bypassed its own busy lock')
                _, calls = invoke(independent, 'start')
                check(opening_call(calls, selected, 'ng', required),
                      f'{independent}: blocked by the other role\'s lock: {calls}')

    # An icon-only change must install a new icon, and unchanged icon bytes
    # preserve the idempotent install path. Never write into the source bundle.
    dock_app = home / 'Applications' / 'Chrome Automation.app'
    source_snapshot = {p: p.read_bytes() for p in (source_info, source_icon, executable)}
    result, _ = invoke('sh', generator)
    check(result.returncode == 0, f'initial Dock app generation: {result.stderr}')
    dock_info = dock_app / 'Contents/Info.plist'

    def dock_icon():
        if not dock_info.is_file():
            return None
        name = plistlib.loads(dock_info.read_bytes()).get('CFBundleIconFile')
        if not name:
            return None
        icon = dock_app / 'Contents/Resources' / name
        if not icon.is_file() and not name.endswith('.icns'):
            icon = icon.with_name(icon.name + '.icns')
        return icon.read_bytes() if icon.is_file() else None

    check(dock_icon() == source_snapshot[source_icon], 'Dock app does not show the chosen channel icon')
    check(all(p.read_bytes() == value for p, value in source_snapshot.items()), 'installer modified the source bundle')
    source_icon.write_bytes(b'Updated channel icon fixture\n')
    result, calls = invoke('sh', generator)
    check(result.returncode == 0 and dock_icon() == b'Updated channel icon fixture\n'
          and any(call[0] == 'sign' for call in calls),
          f'icon-only update did not install and sign the new icon: {result.stderr}')
    result, calls = invoke('sh', generator)
    check(result.returncode == 0 and not calls, f'unchanged icon triggered an update: {calls}, {result.stderr}')

    if failures:
        sys.exit('FAIL:\n' + '\n'.join(failures))
print('PASS: selected Chrome identity, foreign holders, kernel guard and matching Dock icon')
PY
