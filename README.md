# dotfiles

Personal dotfiles for Ubuntu WSL2 with fish shell + AI coding tool configuration (Claude Code, Codex CLI, OpenCode, Gemini). Uses [Dotbot](https://github.com/anishathalye/dotbot) for symlink management.

Two-layer setup:

- **Public layer** (this repo): shell/editor/git config, AI tool settings, the generic skills, operating doctrine (`shared/AGENTS.md`, `WORKFLOW.md`, `KNOWLEDGE.md`).
- **Private overlay** (`dotfiles-mic/`, optional git submodule): org-specific skills + agents + private git/shell config. Only fetched on machines with auth to the private repo.

## Prerequisites

```bash
# CLI tools (apt or nix): ripgrep, delta, tmux, jq

# WSL clipboard helper
curl -sLo /tmp/win32yank.zip https://github.com/equalsraf/win32yank/releases/download/v0.1.1/win32yank-x64.zip
cd /tmp && unzip -o win32yank.zip win32yank.exe && chmod +x win32yank.exe && mv win32yank.exe ~/.local/bin/
```

## Bootstrap

Public install — no private overlay:

```bash
git clone https://github.com/clemens33/dotfiles.git ~/projects/clemens33/dotfiles
cd ~/projects/clemens33/dotfiles
./install
```

The install script initializes only the public `dotbot` submodule. The private `dotfiles-mic` submodule is **not** auto-initialized — public clones work without auth to the private repo.

### Optional: enable the private overlay

If you have access to the private `dotfiles-mic` repo:

```bash
cd ~/projects/clemens33/dotfiles
git submodule update --init dotfiles-mic
./install
```

The wrapper install script detects the overlay submodule and runs its Dotbot pass automatically when present.

## Commands (just)

[`just`](https://github.com/casey/just) is the entry point for checks and maintenance. `just` alone lists the recipes. Every recipe runs under bash, not under the login shell.

| Recipe | What it does | Network / writes |
|---|---|---|
| `just check` | Runs `lint`, `contract` and `test`, names each failed gate, exits 1 if any failed. CI runs exactly this | none, temp dirs only |
| `just lint` | Shell syntax, fish syntax, shellcheck, parse of tracked JSON / JSONC / TOML / YAML and `gitconfig`, skill lint | none |
| `just test` | `tests/test-*.sh` and `scripts/*-test.sh`, serially | none, temp dirs only |
| `just contract` | Renders the contract into a temp HOME, then compares the installed harness files | none |
| `just versions` | Installed harness versions (`<tool> --version` only, never `muse`); informational | none |
| `just outdated` | Installed versus latest harness versions (`scripts/harness-update.sh --check`) | network, a log in `~/.local/state` |
| `just update [args]` | Updates the harnesses, harness-only: arguments go to `scripts/harness-update.sh` (`--only TOOL`, `--check`, `--include-ae`) | network, installs |
| `just uv-completion [--check]` | Regenerates `fish/completions/uv.fish` from the installed uv (`--check` only compares, exit 1 when stale) | rewrites that one tracked file |
| `just brew` | macOS only: `brew bundle --file macos/Brewfile` | network, installs |
| `just install [args]` | `./install` | symlinks, fetches the dotbot submodule |

`check`, `lint`, `test`, `contract` and `versions` never write tracked files and never call the network. `update`, `brew`, `install`, `outdated` and `uv-completion` run only when you name them.

Requirements:

- `just`, `bash`, `git`, `jq` (`brew install just`, or `sudo apt install just` on Ubuntu 24.04 and newer).
- `python3` with PyYAML, and `tomllib` (Python 3.11+) or `tomli`. The recipes pick the first of `$PYTHON`, `python3`, `/opt/homebrew/bin/python3`, `/usr/bin/python3` that has both. If none does, run `uv run --no-project --python 3.12 --with pyyaml==6.0.3 just check`.
- Optional, a step prints `SKIP` when missing: `shellcheck`, `fish`.
- Optional submodules: `tests/test-install-blocks.sh` needs `git submodule update --init dotbot`. `tests/test-render-contract.sh` and `scripts/eval-skills-test.sh` need the private overlay (`git submodule update --init dotfiles-mic`). Without them the test prints `SKIP`.

`render-contract.sh --check` writes the absolute source path into each installed header. From a worktree or another clone, `just contract` therefore compares body and mode, and reports `SKIP (known limit)` when only the header path differs. Body or mode drift fails with the target name. Fix drift with `./install`. The same recipe checks the rendered profile settings: a symlink to this repo's `claude/settings.json` (the state before the first `./install` of the renderer) reports `SKIP (legacy symlink, run ./install)`; a stale regular file or a foreign symlink fails with the differing key paths.

## What's included

| Config | Source | Symlinks to |
|---|---|---|
| Fish shell | `config.fish`, `fish/functions/`, `fish/completions/uv.fish` | `~/.config/fish/` (`fish/completions/uv.fish` is generated: `just uv-completion` refreshes it after a uv upgrade, and `just test` fails locally while it is stale; the test skips under CI or without uv) |
| tmux | `tmux.conf` | `~/.tmux.conf` |
| Git | `gitconfig` | `~/.gitconfig` |
| Vim | `vimrc` | `~/.vimrc` |
| Bash aliases | `bash_aliases` | `~/.bash_aliases` |
| Claude Code | `claude/settings.json`, `claude/mcpServers.json` | `~/.claude/`; `~/.claude-p/`, `~/.claude-m/` and `~/.claude-mic/` get a rendered `settings.json` (see below) |
| Browser MCP servers (opt-in) | `claude/browser-mcp.json` | `~/.config/ae/browser-mcp.json` (symlink; see [Browser MCP servers](#browser-mcp-servers-off-by-default)) |
| Rust language server (opt-in) | `claude/rust-lsp.settings.json` | `~/.config/ae/rust-lsp.settings.json` (symlink; see [Rust language server](#rust-language-server-off-by-default)) |
| GitHub Copilot CLI | Native settings command + rendered instructions + merged MCP; auth/preferences remain CLI-owned | `${COPILOT_HOME:-~/.copilot}/` |
| Codex CLI | `codex/config.toml` | `~/.codex/config.toml` |
| OpenCode 2 | `opencode/opencode.jsonc` | `~/.config/opencode/opencode.jsonc` |
| Antigravity CLI (`agy`) | `antigravity/settings.json` | `~/.gemini/antigravity-cli/settings.json` |
| OpenDesign | `open-design/compose.yaml`, `open-design/Dockerfile`, `bin/open-design` | `~/.config/open-design/compose.yaml`, `~/.config/open-design/Dockerfile`, `~/.local/bin/open-design{,-mcp}` |
| `jobs-budget` | `bin/jobs-budget` | `~/.local/bin/jobs-budget` — prints how many parallel jobs a test/build run should use from the CPU free right now (`pytest -n "$(jobs-budget)"`); an idle machine yields every core minus a reserve (default `floor(ncpu / 8)` clamped to 1–4, or 0 on one or two CPUs, so 2 on 18 cores; `JOBS_BUDGET_RESERVE=<n>` overrides, `0` gives every core back). `jobs-budget --max` prints that cap with no 1 s sample. Cargo's global default is `[build] jobs = -2` in `rust/cargo-config.toml` (`~/.cargo/config.toml`, the lowest layer: a repo config, `CARGO_BUILD_JOBS` and `-j` win). Nextest has no global default: a bare run in a repo without a nextest config uses one test thread per CPU, so pass `-j "$(jobs-budget)"` |
| AI skills | `skills/<name>/` | `~/.claude/skills/<name>/`, `~/.agents/skills/<name>/` |

The AI contract is the one exception: it is **rendered**, not symlinked. See
[How the contract reaches each tool](#how-the-contract-reaches-each-tool).

## AI operating doctrine

- **`shared/AGENTS.md`** — the contract: rules to never break (auto-loaded by every tool).
- **`WORKFLOW.md`** — triage (S/M/L bucket mandates), anti-patterns, skill cross-reference.
- **`KNOWLEDGE.md`** — field knowledge, source-tiered references; the header gives its refresh date. Older model history is in `KNOWLEDGE-CHANGELOG.md`.

See the `manage-skills` skill for the two-layer model — when to add a generic skill here vs. a domain-specific skill in the private overlay.

### Where doctrine lives

| File | Role | Visibility |
|---|---|---|
| `shared/AGENTS.md` | Contract — rules to never break | Rendered, not linked: `scripts/render-contract.sh` concatenates `shared/AGENTS.md` with the private overlay's `AGENTS-MIC.md` into the global instruction file of Claude Code / Codex / OpenCode / Antigravity / GitHub Copilot CLI (`${COPILOT_HOME:-$HOME/.copilot}/copilot-instructions.md`). Grok via its own short pointer + Claude compatibility; Muse imports `~/.claude/CLAUDE.md` with project → Claude Code → Codex precedence |
| `WORKFLOW.md` | Doctrine — how to approach a task | Read on demand by any tool via absolute path (`~/projects/clemens33/dotfiles/WORKFLOW.md`) |
| `KNOWLEDGE.md` | Field knowledge — the current state of the field; `KNOWLEDGE-CHANGELOG.md` holds archived model history | Read on demand by any tool via absolute path (`~/projects/clemens33/dotfiles/KNOWLEDGE.md`) |
| `skills/large-feature/SKILL.md` | Full-rigor L playbook | Claude Code / OpenCode via `~/.claude/skills/`; Codex and Muse via `~/.agents/skills/` per-skill links; Grok reads `~/.claude/skills/` natively; Antigravity via `~/.gemini/config/skills` → `~/.claude/skills` |
| `skills/diagnose/SKILL.md` | Bug-shaped task loop | Same visibility as above |
| `skills/*/SKILL.md` (many skills) | Operational recipes + doctrine-shaped playbooks | Same discovery paths as above; all public/overlay skills linked per-skill for Claude Code and Codex via their Dotbot manifests; Codex-managed `~/.codex/skills/.system` stays separate |
| `agents/*.md` | Claude Code-specific subagent definitions (domain-specific, typically supplied by a private overlay) | Claude Code only via `~/.claude/agents/` symlink; not available to Codex / OpenCode / Antigravity without explicit per-tool support (Grok reads ~/.claude/agents/ natively) |

### How the contract reaches each tool

`scripts/render-contract.sh` concatenates `shared/AGENTS.md` with the private
overlay's `dotfiles-mic/AGENTS-MIC.md`, when that submodule is checked out, and
writes the result as a **regular file** into every harness identity:

```
~/.claude/CLAUDE.md       ~/.codex/AGENTS.md
~/.claude-p/CLAUDE.md     ~/.config/opencode/AGENTS.md
~/.claude-m/CLAUDE.md     ~/.gemini/config/plugins/dotfiles/rules/AGENTS.md
~/.claude-mic/CLAUDE.md   ~/.copilot/copilot-instructions.md
```

`./install` runs the renderer; nothing links to `shared/AGENTS.md` any more. The
renderer creates no identity of its own — it skips any whose directory is
missing. `./install` is what provisions them: the public pass creates
`~/.claude-p`, `~/.claude-m` and `${COPILOT_HOME:-$HOME/.copilot}`, the private overlay's pass creates `~/.claude-mic`. So
a public-only clone has no `~/.claude-mic`, and the renderer simply skips it.

Concatenation rather than a second file, because it is the only portable
option. Measured 2026-09-09: of the five harnesses, only Claude Code reads an
instruction file one level *above* a git root, and only under the name
`CLAUDE.md`; Codex, Grok, `agy` and OpenCode read nothing above the repo root.
Directory-scoped org rules therefore cannot be made to work everywhere, so the
org half ships inside the file each tool already loads.

- **Regenerate**: `./install`, or `scripts/render-contract.sh` on its own. The
  private overlay's Dotbot pass runs the renderer a second time on purpose:
  `~/.claude-mic` is created *in* that pass, so only the second call can reach
  it. Do not "tidy" that duplicate away — a clean machine would then need two
  `./install` runs. Re-rendering the other seven targets is a no-op.
- **Check for drift**: `scripts/render-contract.sh --check` lists stale targets,
  exits 1, and writes nothing. The daily harness updater runs it as its
  `contract` step and only reports — it never re-renders behind your back.
- **Never edit a target.** Each one opens with a generated-file header; edits
  are lost on the next install. Edit the source, then re-run `./install`.
- **Without the private overlay** the render is public-only. A public clone
  installs and works with no missing pieces.
- **Grok is unchanged**: `grok/AGENTS.md` → `~/.grok/AGENTS.md` stays a symlink
  because of grok's 10k-char rules cap, and grok picks the full contract up
  through its Claude-compatible read of `~/.claude/CLAUDE.md`.
- **Profile settings are rendered too** (`claude-p`, `claude-m`, `claude-mic`). Claude Code
  loads `~/.claude/CLAUDE.md` as the ancestor project file of `$HOME`, so a
  profile session would load the contract twice. `scripts/render-claude-settings.sh`
  writes `settings.json` in `~/.claude-p`, `~/.claude-m` and `~/.claude-mic` as regular
  files: `claude/settings.json` plus a `claudeMdExcludes` entry for that one path.
  A setting for one profile only goes into an overlay,
  `claude/settings.<profile>.json`, which is merged over the source for that
  profile (objects merge, other values replace). `claude/settings.claude-mic.json`
  sets `model: fable` there, while plain `claude`, `claude-p` and `claude-m` keep the source model.
  Claude Code reads the file from `$CLAUDE_CONFIG_DIR`, so it covers every launcher,
  including `ae`, which bypasses the fish functions. Plain `~/.claude/settings.json`
  stays a symlink. The exclude would drop the contract from plain `claude`, where `~/.claude/CLAUDE.md` is the user memory.
  `./install` overwrites runtime changes made inside a profile (a plugin toggle,
  a model choice) and prints `WARN` with the differing key paths. To keep such a
  change, promote it into `claude/settings.json` or the overlay first;
  `scripts/render-claude-settings.sh --check` and `just contract` show the same
  diff before you install. An edit to either file reaches the profiles only after
  `./install`.

## GitHub Copilot CLI

The public install renders the complete shared contract into
`${COPILOT_HOME:-$HOME/.copilot}/copilot-instructions.md` and reconciles the
public MCP servers (none by default) into that home's `mcp-config.json`. Copilot discovers
existing `~/.agents/skills` natively; no duplicate skill tree is installed.
Existing repository instructions remain in effect alongside the personal contract.

The MCP adapter converts Claude `stdio` definitions to native `local` entries
with `tools: ["*"]`. It owns no name at present: the managed source
`claude/mcpServers.json` is `{}` and a source that declares a server fails the
closed schema. The retired names Serena, Context7, OpenDesign and Chrome DevTools
are only deleted: an entry left in the native file is removed on the next
install; machine-local servers and unrelated fields survive. The Claude and Muse
merges keep the same kind of retired-name list (Serena, retired 2026-11-07;
Context7, OpenDesign and Chrome DevTools, retired 2026-11-09), so an old
installed entry disappears on the next install. Invalid managed schema fails without rewriting the
target. The resulting regular file is mode0600. Tool discovery does not add
blanket tool, path or URL permissions.

Authentication/state `config.json` and other preferences stay CLI-owned. Install
sets only `copilot config includeCoAuthoredBy false`, matching the commit metadata
contract. Both that command and generated targets honor `COPILOT_HOME`.

The scheduled updater includes `copilot update stable` under its existing deadline
and retries. `--only copilot --check` compares the active CLI with GitHub's latest
stable release and does not run update; an older active version returns nonzero.
The npm loader manifest can be older than the active downloaded native package
and is not the installed-version oracle. A successful install/update records
`~/.local/state/harness-update/copilot-installed`: if Copilot later disappears
(for example after a mise Node change), the updater fails with a restore message.
A fresh host without a CLI or marker skips. Check mode writes only routine updater
logs, never the installed marker, native settings or update cache. Native
`autoUpdate` remains at the user's existing value (default true).

The optional private overlay supplies gateway entries and a per-launch shim.
Its accepted key-inheritance boundary is documented in the overlay README.
Legacy Fish `g`/`ghg`/`gitg` aliases still use the retired `gh copilot suggest -t`
interface; this integration does not redesign them. Invoke `copilot` directly.

## OpenDesign

The public install wires a persistent local [OpenDesign](https://github.com/nexu-io/open-design)
daemon and web UI. It builds no image and starts no container. Install and start
it explicitly — `open-design install` builds the local image first, so a clean
machine never starts against a missing one:

```bash
./install
open-design install
open-design open
```

Open `http://127.0.0.1:7456`. This trusted local setup disables OpenDesign's API
authentication and binds the published port strictly to `127.0.0.1`; it is not
reachable on the LAN. Do not change the bind address without restoring
authentication and TLS in front of the service.

Common operations:

```bash
open-design build       # build the local image from the pinned base digest
open-design start       # create/start and wait until healthy
open-design stop        # stop; keep container and data
open-design restart     # recreate and wait until healthy
open-design status
open-design logs --tail 100
open-design health
open-design version
open-design down        # remove container/network; keep both named volumes
```

### Installing a design-system package

`sync-package` installs a finished OpenDesign design-system package — a
directory holding `manifest.json`, `DESIGN.md` and `tokens.css` — into the
daemon's persistent storage:

```bash
open-design sync-package /path/to/package
open-design cli design-systems show user:<id>
```

The command is generic: the id, and everything else about the package, comes
from its `manifest.json`. It streams the directory into the container (no repo
is ever mounted), places it under `/app/.od/design-system-sources/<id>`, and on
the first run asks OpenDesign's own local-install API to add it to the catalog.
Later runs replace the files in place, so the catalog entry and its id survive.

It only ever touches a package it installed itself. A source directory without
its marker file, or a catalog entry pointing somewhere else, is refused rather
than overwritten. If the transfer, the install call, or the post-install
validation fails, the previous package is moved back and the catalog entry this
run created is removed.

This is a **pinned-version compatibility surface**. The package format belongs
to the OpenDesign release named above, not to a stable interchange standard:
`manifest.json` is validated against that release's
`design-systems/_schema/manifest.schema.ts`. When the pinned digest moves,
re-validate a package before trusting a sync.

`import-design-system` is a different thing and stays as it was: it runs
OpenDesign's own importer, which scans a source tree and emits its own canonical
package. Use it for a foreign project; use `sync-package` when you already have
a package you want installed verbatim.

### Image, updates, and data

The container image is a thin local derivative, `open-design-vela:0.21.1-vela0.0.33`,
built by `open-design/Dockerfile` from release `0.21.1` pinned by immutable
multi-architecture index digest
`sha256:441daca881e699657bacf28e0c27b16cd6be551dfff4bd63368dd74bec581f39`.
The Dockerfile is COPY-free and builds with no build context at all: a Docker
build context cannot follow the Dotbot symlink that installs it, and widening
the context to this checkout would ship the whole repo to the daemon.

It is deliberately outside `scripts/harness-update.sh`. To update or roll back,
change the `FROM` digest in `open-design/Dockerfile`, then run
`open-design build && open-design restart`. Nothing is pulled by tag and no
lifecycle command rebuilds, so the running image only ever changes when you
build it.

Two named Docker volumes hold all state and both survive `open-design down`:

| Volume | Holds |
|---|---|
| `open-design_open_design_data` | Projects, artifacts, design systems (`/app/.od`) |
| `open-design_open_design_vela_data` | The container home, including the Vela sign-in (`/home/open-design`) |

Full data deletion is intentionally not wrapped. After separately confirming
data loss, stop the stack and explicitly remove the exact volume you mean, e.g.
`docker volume rm open-design_open_design_data`. Sign out in the UI before
deleting the Vela volume — see below.

### Vela sign-in

Upstream's published image ships the daemon but never bundles the Vela CLI, so
on the official image the UI's **Sign in to OpenDesign** fails with
`vela binary not found; install vela or configure VELA_BIN`
(nexu-io/open-design issue #5700; Docker/Compose is only partially supported
upstream). `open-design/Dockerfile` is the local answer: it adds Alpine
`gcompat` plus the exact `@powerformer/vela-cli` 0.0.33 that tag 0.21.1 pins,
and fails the build if `vela --version` is not `0.0.33`.

Signing in is still a human device activation. OpenDesign prints an activation
URL and user code; opening the link and approving it happens on your own device,
and nothing in this repo logs in for you. The container is headless, so its own
attempt to open a browser fails by design — use the URL the UI shows.

The resulting session is a bearer credential on disk in the container home —
the daemon reports its config at `/home/open-design/.amr/config.json` — inside
`open-design_open_design_vela_data`. Treat that volume as secret material: do
not export, back up, or copy it, and do not move it between machines.
`open-design down` deliberately leaves the authenticated session in place so a
restart does not force a new sign-in. When retiring it, sign out in the UI
first, then remove the volume explicitly.

Import one local design-system package without mounting a repository or home
directory:

```bash
open-design import-design-system ./path/to/brand --name "Brand" --json
```

The wrapper streams only that directory to a unique container `/tmp` path,
imports it in `hybrid` mode, then removes the exact temporary path. A current
package centers on `DESIGN.md` and can add `manifest.json`, compiled
`tokens.css`, component fixtures, assets, and provenance/evidence. Legacy
directories containing only `DESIGN.md` remain compatible.

The OpenDesign MCP bridge (`open-design-mcp`) has not been a managed MCP server
since 2026-11-09: its 22 tools cost about 7k tokens of definitions whenever a
harness loads them eagerly, and only design sessions use them. The bridge itself
stays installed and runnable. Every `./install` deletes a user-level
`open-design` entry from each Claude identity's `.claude.json` that exists, from
Muse, from Copilot and from Antigravity (`scripts/agy-mcp-retire.sh`). Codex and
OpenCode link to a source that no longer lists it, and Grok copies one. Enable
the bridge on demand, in a scope the install never touches.

OpenDesign 0.21.1 does not support Docker/Compose MCP snippets or shared HTTP
transport upstream, so the bridge is a locally tested `docker exec -i` stdio
compatibility command. It needs the running container (`open-design start`).
Muse Code 1.0.3 exposes no MCP client configuration and is not integrated.

Direction matters: a host harness can call OpenDesign's MCP to read projects and
write artifacts. The isolated container cannot launch host Claude/Codex/OpenCode
binaries. Generation initiated in the OpenDesign UI therefore needs its own BYOK
provider configured in OpenDesign; host subscriptions and credentials are not
mounted or copied into it.

### Enable the MCP on demand

Run `open-design start` first. Each command below was run against the installed
CLI (versions under the table) in a throwaway `HOME` or config directory.
"Not verified" means it could not be shown to work.

| Harness | Scope and command | Verified |
|---|---|---|
| Claude Code | One project, private (stored under `projects["<cwd>"].mcpServers` in the identity's `.claude.json`): `claude mcp add --scope local open-design -- open-design-mcp`. Undo: `claude mcp remove open-design --scope local`. | yes |
| Claude Code | Shared project file `./.mcp.json`: `claude mcp add --scope project open-design -- open-design-mcp` | yes (file written; the approval prompt on first use is not exercised) |
| Codex | One session: `codex -c 'mcp_servers.open-design.command="open-design-mcp"'`. Do not use `codex mcp add`: it writes `~/.codex/config.toml`, which links into this repo. | yes (`codex -c … mcp list` shows it enabled) |
| Grok | One project, `./.grok/config.toml`: `grok mcp add --scope project open-design open-design-mcp`. The default `--scope user` is replaced by the next install. | yes (`grok mcp list` shows `(project)`) |
| OpenCode | One project, `./opencode.json`: `opencode mcp add open-design -- open-design-mcp`. Do not add `--global`: it writes `~/.config/opencode/opencode.json`, which the install never cleans, so the server would stay on everywhere. | file written in the managed `mcp.servers` shape; server load not verified (`opencode mcp list` could not start beside the running service) |
| Antigravity (`agy`) | Machine-wide only, no project scope: `agy mcp add open-design open-design-mcp`, then `agy mcp disable open-design` or `remove`. The next `./install` removes it again. | yes (`add`, `list`, `remove`) |
| Copilot CLI | Workspace file `./.mcp.json` (or `./.github/mcp.json`) with `{"mcpServers":{"open-design":{"type":"local","command":"open-design-mcp","args":[],"env":{},"tools":["*"]}}}`. Copilot reads it only in a trusted folder (`trustedFolders` in `~/.copilot/config.json`). `copilot mcp add` is user-level and removed by the next install. `--additional-mcp-config` is per session by `copilot --help` ("for this session"), but `copilot mcp list` never shows its servers. | discovery verified (`copilot mcp list` shows it under "Workspace servers" in a trusted folder); launch not exercised; `--additional-mcp-config` not verified |
| Muse Code | No MCP client configuration. | not applicable |

Versions checked: Claude Code 2.1.319, Codex 0.167.0, Grok 1.0.77, OpenCode 2.2.6,
Antigravity 1.5.3, Copilot CLI 1.0.107.

To remove the app, run `open-design down`, delete the two named volumes
according to the data-retention choice above (sign out in the UI before retiring
the Vela volume) and drop the `open-design` links from `install.conf.yaml`.

#### Browser MCP servers: off by default

`chrome-devtools` and `playwright` start no process unless a seat opts in
(2026-11-09: dozens of idle `chrome-devtools-mcp` and `playwright-mcp` processes
and an `npx` registry check at every agent start). `./install` removes a stale
user-level `chrome-devtools` from every provisioned Claude home, Muse, Copilot and
Antigravity, and links `claude/browser-mcp.json` to
`~/.config/ae/browser-mcp.json`. That file pins Chrome DevTools at
`chrome-devtools-mcp@1.8.0` (with `--no-usage-statistics --no-performance-crux`)
and runs `@playwright/mcp@0.0.84` through `ae-browser-rec playwright-base`.
Update the Chrome DevTools pin in that file, in `codex/config.toml`, in
`opencode/opencode.jsonc` and in the commands below together.
`chrome-devtools` uses the signed-in watch browser on port 9222,
`chrome-devtools-headless` the headless browser on port 9223, and `playwright`
launches its own browser. The two `chrome-devtools` servers in this file start their
browser on the first tool call (see "Start on demand").

Playwright keeps automatically named artifacts out of Git workspaces in
`~/.local/share/ae/playwright-output/<UTC>-<session>-<seat>-<pid>/` and prunes
launch directories older than 14 days. Explicit filenames still resolve against the workspace.

`playwright` runs `--headless`.

#### Three browsers (2026-12-06)

A click on the Google Chrome icon in the Dock used to activate the automation
Chrome instead of starting yours, because both were `com.google.Chrome`. Each
browser is now its own Google-signed app with its own bundle id, profile and
port:

| Browser | App | Data | Port | MCP server | Started by |
|---|---|---|---|---|---|
| Your normal Chrome | Google Chrome | the default | none, never | none | you |
| Signed-in watch browser | Google Chrome Beta | `~/.chrome-automation` | 9222 | `chrome-devtools`, behind `ae-browser-watch-guard` | the first tool call of a seat, or you with `chrome-debug` |
| Headless browser | Google Chrome Dev | `~/.chrome-automation-headless` | 9223 | `chrome-devtools-headless`, behind `ae-browser-watch-guard` | the first tool call of a seat, or any seat with `chrome-headless` |

Seat guidance: **work headless by default** (`chrome-devtools-headless`). Work
that you want to watch, or that needs your login, goes to the watch browser on 9222.
A seat does not start a browser by hand: its first tool call does (see "Start on
demand"). The headless profile holds no sign-in: do not sign in there. It runs on a mock keychain (`--use-mock-keychain`), so Dev never
asks for the keychain item "Chrome Safe Storage".

Both apps are Homebrew casks installed into `~/Applications` (`macos/Brewfile`;
`/Applications` needs sudo): `brew install --cask --appdir=$HOME/Applications
google-chrome@beta google-chrome@dev`. The launcher looks in `/Applications`
first, then `~/Applications`; `CHROME_AUTOMATION_APP` and `CHROME_HEADLESS_APP` name
another bundle. Chrome Beta's icon is the Chrome logo with a blue BETA ribbon, so
the Dock tile differs from your normal Chrome at a glance. The headless browser has no Dock
entry. Dev is Google's weekly channel and updates itself (the cask is `auto_updates`);
`brew upgrade --cask --greedy google-chrome@dev` adds it to Homebrew's upgrade check and
upgrades only when a newer version exists. It replaced Canary on 2026-12-06 because Canary
is a daily build; a Canary install may stay or go.
An older Chrome may reject or misread a profile that a newer Chrome wrote. On 2026-12-06 one
Canary run took `~/.chrome-automation-headless` to 161.0.8204.0, newer than the installed Dev
161.0.8198.0. Dev has not opened that profile (the live check used a throwaway profile). The
profile holds no sign-in: if `chrome-headless` does not start for that reason, move it aside
under an unused name (`mv ~/.chrome-automation-headless ~/.chrome-automation-headless.canary-$(date +%Y%m%d-%H%M%S)`)
or wait for the next Dev update.

`bin/chrome-automation` is the only launcher. The fish function `chrome-debug`
calls it for the watch browser. `chrome-headless` is the same file under its
second name (`bin/chrome-headless`, a symlink) and runs the headless browser. In
another shell, run `chrome-automation` (watch) or `chrome-headless` with the same
arguments. Never start Chrome with `--remote-debugging-port` any other way. The two
launchers use separate locks, profile flags, port checks and process records: each
signals only its own instance, and both can run at once.

| Command | Effect on macOS |
|---|---|
| `chrome-debug` (or `chrome-debug start`) | For you only (the default mode is visible). Makes sure the watch browser runs. If none runs, starts the default mode: visible, or what `CHROME_AUTOMATION_MODE` names (`headless` or `visible`). A running instance keeps its mode. |
| `chrome-debug headless` | Rare: runs the signed-in profile headless on 9222. Switches to it; nothing to do when it already runs headless. |
| `chrome-debug visible` | For you only. Starts a watchable instance that has not been the front app, or restarts the running one into it, and opens its first window in the background. |
| `chrome-debug dock` | For you only. What the older launcher app "Chrome Automation" runs: it brings up the visible mode and never restarts a running visible instance. |
| `chrome-debug ensure` | For any seat. The on-demand start: when nothing runs, starts the visible mode in the background. Otherwise changes nothing: it never signals, never activates and never replaces a running instance. Refuses while paused, and beside a Chrome Beta on its default profile. |
| `chrome-debug signin` | For you only. Stops the instance and opens a window on the same profile without a debugging port, so no seat can attach. Quit it with Cmd+Q: the mode that ran before starts again. |
| `chrome-debug stop` | Stops the watch browser with SIGTERM and pauses it: no seat starts it until you start the browser again (`chrome-debug`, `visible`, `headless`, `dock` or `signin` clear the pause). |
| `chrome-debug status` | Names the mode and the process, and the pause. Changes nothing. |
| `chrome-automation dockclick` | The Dock-click helper (LaunchAgent, see "Dock-click helper"). Turns a fresh plain Chrome Beta into the watch browser. Not for seats or terminals. |
| `chrome-headless` (or `start`) | Starts the headless Dev on 9223 when none runs (any seat may). |
| `chrome-headless ensure` | The on-demand start of the headless browser: starts it when none runs, else changes nothing. |
| `chrome-headless stop` / `status` | Stops it with SIGTERM / names the process and changes nothing. |

`visible`, `dock` and `signin` are refused when `AE_SESSION` or `CLAUDECODE` is
set, and so is a bare start that would launch visible (the default): a guard
against accidental use, not an authorization boundary. `ensure` is open to seats. Switching, stop and signin
signal only an instance that both `ps` and the kernel's process record identify as
ours (the app's `CFBundleExecutable`, the role's profile and port), and only while
that record is unchanged. Any other Chrome on the profile, such as a window you
opened without these commands or a Chrome that ran there before the channel change,
is refused and never signalled.

#### Start on demand

Nothing keeps a browser running. Cmd+Q on the watch browser is a quit: it stays
down until something asks for it (2026-12-07; the earlier keep-alive agent made
the browser impossible to quit, and it is removed).

`ae-browser-watch-guard` stands in front of both `chrome-devtools` servers. Before
it forwards a tool call, it runs `chrome-automation ensure` (9222) or
`chrome-headless ensure` (9223) and waits until the port serves. A server start,
`tools/list` and a call that the guard itself refuses start nothing. So an idle
`-web` seat starts no browser. A permitted call whose start fails gets a tool error. The check costs about 0.2 s per tool call.

| State at a tool call | What happens |
|---|---|
| The browser serves its port | The call is sent. |
| Nothing runs | The browser starts in the background (watch: visible, without activation) and the call is sent. This also holds for a seat that used it before you quit it. |
| After `chrome-debug stop` (watch) | Tool error: the browser is paused until you run `chrome-debug`. |
| A plain Chrome Beta runs (a Dock click while the watch browser was down) | With the Dock-click helper enabled, a fresh one becomes the watch browser within seconds; a call in that window may wait on the lock or get one tool error. Otherwise, and for an older one: tool error that names it; you quit it (Cmd+Q). |
| Another process holds the profile or the port | Tool error that names the process. Nothing is signalled or started. |
| A sign-in window is open, or the start fails or hangs | Tool error. The call is not sent. The next call is a fresh try. |

The launcher has `CHROME_AUTOMATION_TIMEOUT` (default 20 s) for each step. The
guard ends a launcher that takes longer than five times that plus 5 s (105 s):
SIGINT, so that its rollback runs, then SIGKILL after 3 s. A closed connection or
SIGTERM during a start ends it the same way. A call that you cancel during a start
is still sent when the start ends.

Only guarded routes start a browser. The shipped configs `claude/browser-mcp.json`
and `opencode/opencode.jsonc` are guarded, and so is a command from the opt-in table
below that names `ae-browser-watch-guard` (OpenCode, Grok, Antigravity, Copilot). Codex (`codex/config.toml`) and the recording route
(`browser-mcp-rec.json`, `ae-browser-rec`) reach 9222 without the guard: such a
seat runs `chrome-automation ensure` first. On Linux and WSL `ensure` does
nothing, so the server attaches to the browser that already runs, as before.

A Mac that enabled the removed keep-alive agent unloads it once:
`launchctl bootout gui/$(id -u)/at.clemens.chrome-automation-watch`, then delete
`~/Library/LaunchAgents/at.clemens.chrome-automation-watch.plist`.

#### Focus guard for the watch browser

`chrome-devtools` (9222) runs behind `ae-browser-watch-guard`, a stdio filter in
front of the pinned server. It forces `new_page` `background=true` (missing, false
and non-boolean all become true), removes `select_page` `bringToFront`, and refuses
`new_page` with `isolatedContext` with a tool error: chrome-devtools-mcp 1.8.0 ignores
`background` for an isolated context, so the page would open in the foreground. Use
`chrome-devtools-headless` for isolated pages (the same command in front of it only
starts its browser and rewrites nothing). Everything else passes byte for byte,
and `tools/list` still advertises the two options. The guard does not stop pages
that raise themselves (`window.open`, `target=_blank`, alerts) or other tools: see
"Visible mode" below. Codex (`codex/config.toml`) and the recording route
(`browser-mcp-rec.json`, `ae-browser-rec`) still reach 9222 without it.

#### Dock tile

The Dock tile is Google Chrome Beta itself, pinned where the launcher tile "Chrome Automation"
sat. The watch browser runs as `com.google.Chrome.beta`, so the running dot appears under that
tile, a click activates the running instance, and Beta has no second tile. The launcher tile never
could do this: its bundle is another app, and Beta always gets its own tile. Set it up by hand,
once (`./install` does not run it). `apply` replaces an existing launcher tile "Chrome Automation".
Without one, drag Google Chrome Beta from `~/Applications` into the Dock once yourself: `apply` refuses
when the Dock holds neither the launcher tile nor a Chrome Beta tile.

```
scripts/chrome-automation-dock.py plan          # shows the change, writes nothing
scripts/chrome-automation-dock.py apply         # backup, replaces the tile, restarts the Dock once
```

`apply` writes a full `defaults export com.apple.dock` to
`~/.local/state/chrome-automation/dock-backup-*.plist`, replaces only the one tile (same position,
every other entry untouched) and prints the exact command to go back:
`scripts/chrome-automation-dock.py restore [BACKUP]` swaps the launcher tile back in place of the Beta
tile and keeps Dock changes made after the backup; if a restore fails, the command to pin Chrome Beta
again is `apply`. `apply` also refuses a Chrome Beta tile with the wrong path or bundle id: such a
tile keeps the running dot detached, so remove it by hand first.

The tile opens the watch browser only while that browser runs. A started Chrome Beta that has no
debugging port cannot be attached to, and Chrome 136 and later ignore `--remote-debugging-port` on
the default data directory ([Chrome blog](https://developer.chrome.com/blog/remote-debugging-port)).
A policy or a symlinked data directory cannot add the port to a plain launch of the app. When the
watch browser is down, start it with `chrome-debug`, not with the tile, unless the Dock-click
helper below is enabled: it turns that plain start into the watch browser.

| State at the click on the Beta tile | What happens |
|---|---|
| The watch browser runs, with a window | The app comes to the front (a click activates the app; Chrome shows its windows). The dot stays under the tile. |
| It runs, its windows are minimized or all closed | Chrome handles the reopen of the app: it restores or opens a window (expected from Chrome's behavior; not yet measured on this Mac, see "Not measured"). |
| Nothing of it runs (quit, `stop`, after a login) | Launch Services starts a plain Chrome Beta on its default profile, without the port. With the Dock-click helper enabled, it quits that Chrome Beta and starts the watch browser in front (and clears a `stop` pause). Without it, quit it (Cmd+Q), then run `chrome-debug`. |
| `chrome-debug headless` runs on 9222 | The click reaches a process without a window: nothing appears. `chrome-debug visible` switches to the visible mode. |

Every signed-in start or mode change (`chrome-debug`, `visible`, `headless`, `dock`, `signin`, `ensure`)
refuses while such a plain Chrome Beta runs, before it stops or opens anything, and names the
process. None of them signals it: a start beside it would give you two Chrome Beta processes on one
Dock tile. Only the Dock-click helper quits one, and only a fresh one (below); an older one is yours
to quit. `chrome-debug stop` still works. The race between the check and the start closes in the launcher: `ensure` opens Beta with Launch
Services' normal single-instance rule (no `-n`). A Chrome Beta that starts at the same moment is
reused by Launch Services, no start marker appears, and `ensure` ends with a refusal. The other modes
keep `open -n`.

The older launcher app (`scripts/chrome-automation-app.sh`, `chrome-debug dock`) still works as an
optional entry. It is no longer pinned.

#### Dock-click helper

An opt-in LaunchAgent, `at.clemens.chrome-automation-dockclick`, runs `chrome-automation dockclick`
from login on (owner decision D65, 2026-12-07). It waits on macOS launch notifications for Chrome Beta
(NSWorkspace, through a small `osascript` JavaScript bridge) and sleeps between launches: near-zero
idle CPU (measured 2026-12-07: 0.0 % in `ps`, 0.08 s of CPU in 20 s, about 30 MB resident). It never starts Chrome Beta on its own: Cmd+Q on
the watch browser stays a quit, and `chrome-debug stop` keeps it down until the next click.

When a launch arrives, it converts only this process: the kernel's record (`KERN_PROCARGS2`) shows
the Beta executable with no argument at all, the app's bundle id is `com.google.Chrome.beta`, and the
process started at most 15 s ago (kernel start time). Under the launcher's lock it then:

1. checks the same pid, start time and arguments again, and refuses (signals nothing) when another
   process holds the profile or port 9222, or another plain Chrome Beta runs;
2. checks the identity again and sends SIGTERM to that pid (Chrome ends the session on SIGTERM,
   [chrome_browser_main_posix.cc](https://chromium.googlesource.com/chromium/src/+/HEAD/chrome/browser/chrome_browser_main_posix.cc)); after 10 s, and
   only if the kernel still shows the same process, one SIGKILL, then at most 5 s; a process that is
   gone before the SIGTERM ends the conversion, and nothing starts;
3. starts the watch browser through the normal visible launch, clears the `stop` pause once it serves
   (a click means "start"; a failed start keeps the pause and, unlike `chrome-debug`, signals nothing:
   a watch instance left without a window is named in the log), and brings exactly that pid to the front
   (`NSRunningApplication`, which never launches, at most 5 s). macOS 14 and later may refuse the
   activation of a background agent; the log then says so and the watch browser still serves.

Never signalled: your normal Chrome, Chrome Dev (9223), Canary, the watch browser, and any Chrome Beta
started with arguments (a profile, a helper, anything). A Chrome Beta that ran before the helper
started, or is older than 15 s, keeps today's refusal. A seat's `ensure` during a conversion waits on
the lock and then finds the one watch browser. Each conversion and each skipped launch is logged to
`~/.local/state/chrome-automation/dockclick.log` with the pids.

```
scripts/chrome-automation-dockclick.sh enable    # write the agent plist, load it (login and now)
scripts/chrome-automation-dockclick.sh status    # read-only: plist and launchd state
scripts/chrome-automation-dockclick.sh disable   # unload it and delete its plist (rollback)
```

`./install` does not enable it. The plist is generated, not linked; the agent runs
`~/.local/bin/chrome-automation`, which `./install` links.

#### Visible mode: what can still raise or focus

After each start of this mode the launcher opens one window with an empty tab
itself, through the debugging port (`Target.createTarget` with `background`). In
live runs on throwaway profiles (2026-12-04) neither the start nor this window
took focus. Where the window lands is not guaranteed. In three runs the new
profile also opened a second window (in two of them Chrome listed its search
engine choice page), and the windows came up directly under the front window,
above the others. In one run with other launch switches, among them one that
suppresses that page, the single window came up behind all others. The cause of
the difference is not established. The reason for the launcher's window: while
none exists, a seat's `new_page` without `background=true` takes focus
(measured, 149 ms), and seats often omit it. The port listens before the window
exists, so wait until `chrome-debug visible` has finished before you send seats
to work. If the start fails or you press Ctrl-C, the launcher stops the instance
that carries this start's random `--chrome-automation-launch` switch, and
signals no other. If you interrupt before Chrome has appeared, check
`chrome-debug status`. A restart into visible mode does not bring back tabs.

The following was measured on throwaway profiles with chrome-devtools-mcp 1.8.0
(the base pin), Chrome 158. While the instance has never been the front app:

| Effect | Cases |
|---|---|
| Quiet | the launch; connect and `list_pages`; `new_page` with `background=true`, also when it creates the first window; `select_page` without `bringToFront`; navigate, snapshot, screenshots, click, fill, type, press, hover, evaluate, wait, resize, emulate, `close_page`; an alert on an inactive tab; also while minimized: `list_pages`, snapshot, screenshot, navigate, `select_page` and `new_page background=true` |
| Raises its window to just under your front window, without focus | `new_page` without `background` or with `false` when a window exists; `new_page` with `isolatedContext`; `select_page` with `bringToFront=true`; a `target=_blank` click; `window.open`; an alert on the active tab |
| Takes focus | `new_page` without `background=true` while no window exists, for example after every window of the instance is gone again |

These runs used Chrome 158 (Stable) and the unguarded server; they were not repeated on
Chrome Beta. Behind the guard these raising cases are prevented: `new_page` without
`background` or with `false`, `new_page` with `isolatedContext` (refused) and `select_page`
with `bringToFront=true`. Still open: the `target=_blank` click, `window.open` and an alert
on the active tab.

The `-rec` pin (1.14.0 with `--background-new-pages`) kept every `new_page`
quiet, but `bringToFront`, `target=_blank` and `window.open` still raised.

Once the instance has been the front app (measured with one that started with a
window; clicking into the window or Chrome's own Dock icon, not the "Chrome
Automation" entry, activates it the same way), `new_page` without `background`,
`select_page` with `bringToFront=true` and a `target=_blank` click take focus.
`new_page background=true`, a screenshot and evaluate stayed quiet. To get the
quiet state back, run `chrome-debug visible` again, or `chrome-debug headless`.

Not measured: a click on the Beta tile (front window, running dot, minimized and closed windows)
and the cold click, because they put Chrome windows on your screen and need a slot you name; other calls after activation, alerts and `window.open`
after activation, 1.14.0 after activation, your real profile and its startup
settings, Spaces, full-screen apps and several displays.

#### First use and limits

One-time change on a Mac that ran the earlier launchers (do it in this order):

1. Stop the old automation Chrome with the OLD launcher: `chrome-debug stop`
   (after the merge this launcher treats an old Google Chrome instance on the profile
   as foreign and refuses it; quit it with Cmd+Q then).
2. `brew install --cask --appdir=$HOME/Applications google-chrome@beta google-chrome@dev`
   (or `brew bundle --file macos/Brewfile`), then `./install` (links `chrome-headless` and
   `ae-browser-watch-guard`).
3. `scripts/chrome-automation-dock.py apply` (see "Dock tile"), optional.
4. Run `chrome-debug`, or let the first tool call of a seat start the watch browser.

Keychain: the signed-in profile's cookies are encrypted with the keychain item
"Chrome Safe Storage". Beta uses the same item, because the item name depends on the
branding, not the channel (Chromium `components/os_crypt/common/keychain_password_mac.mm`).
A matching name is necessary but not sufficient: the item's access list can trust only
the app that created it, so Beta may ask for access on its first start. On this Mac
(2026-12-06) it did not ask. A control on throwaway profiles showed that Beta reads the
persistent cookies that Stable wrote, without a prompt (3 of 3; the session cookies were
gone in that control). If a prompt does appear, allow it once ("Always Allow") and never
choose "Reset To Defaults". The real automation profile held 575 cookies in the old
instance and 46 after the first Beta start (counts only). The control rules out a
keychain failure for persistent cookies but does not classify the drop, so the production
M365 sign-in is not verified: if a page asks you to sign in, run `chrome-debug signin`. Beta migrates
the profile forward on first start (Chrome 160; Stable cannot reopen it), and only these
launchers use it. MIC Conditional Access in the visible Beta: not verified. On Linux and WSL `chrome-debug` starts a windowed Chrome
with the port, as before; `chrome-headless`, `headless`, `visible`, `dock`, `signin`,
`stop` and `status` are macOS only.

Playwright is also off where a project `.mcp.json` declares it: `claude/settings.json`
sets `disabledMcpjsonServers: ["playwright"]` for every Claude home. The
assistant repo's `.mcp.json` stays as it is. The ae profiles `sonnet55x-web`,
`sonnet55x-p-web` and `opus55h-mic-web` (every server in the file, through `--mcp-config`)
and `sol62h-web` (chrome-devtools only, through `-c`) opt in at spawn; they
live in `~/.ae/config`, not in this repo. `./install` must have created the
symlink before the first `-web` seat starts.

Each command was run against the installed CLIs (versions under the table) in a
throwaway `HOME`, config directory or project. No real `chrome-devtools-mcp` or
`@playwright/mcp` server was started to check them. "Not verified" means it could
not be shown to work.

| Harness | Opt-in command | Verified |
|---|---|---|
| Claude Code | `claude --mcp-config=$HOME/.config/ae/browser-mcp.json` (all three servers: `chrome-devtools`, `chrome-devtools-headless`, `playwright`). Keep the `=`: the option is variadic, so a space lets it swallow the next word. | yes, with stub servers in a temp `CLAUDE_CONFIG_DIR`: the file adds to the user and project servers, and a same-named `playwright` from the file connects while `disabledMcpjsonServers` lists it |
| Codex | `codex -c mcp_servers.chrome-devtools.enabled=true` (chrome-devtools only) | yes (`codex mcp list`: `disabled` by default, `enabled` with the flag) |
| OpenCode | `OPENCODE_CONFIG_CONTENT='{"mcp":{"servers":{"chrome-devtools":{"type":"local","command":["ae-browser-watch-guard","npx","-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9222","--no-usage-statistics","--no-performance-crux"],"disabled":false}}}}' opencode --standalone`. The default is `"disabled": true`: OpenCode 2 has no `enabled` key and drops it. | default: `opencode debug config --standalone` keeps `disabled: true` for the repo file. Opt-in: not verified: a stub server never showed as connected (`opencode mcp list` exits first), and the opt-in value overriding the file value is not shown |
| Grok | In the project: `grok mcp add --scope project chrome-devtools -- ae-browser-watch-guard npx -y chrome-devtools-mcp@1.8.0 --browser-url=http://127.0.0.1:9222 --no-usage-statistics --no-performance-crux`. The default `--scope user` is replaced by the next install. | `./.grok/config.toml` written as expected; server start not exercised |
| Antigravity (`agy`) | Machine-wide only: `agy mcp add chrome-devtools ae-browser-watch-guard npx -y chrome-devtools-mcp@1.8.0 --browser-url=http://127.0.0.1:9222 --no-usage-statistics --no-performance-crux`, then `agy mcp remove chrome-devtools`. The next `./install` removes it again. | `mcp_config.json` written as expected; server start not exercised |
| Copilot CLI | Workspace file `./.mcp.json` with `{"mcpServers":{"chrome-devtools":{"type":"local","command":"ae-browser-watch-guard","args":["npx","-y","chrome-devtools-mcp@1.8.0","--browser-url=http://127.0.0.1:9222","--no-usage-statistics","--no-performance-crux"],"env":{},"tools":["*"]}}}` in a trusted folder. | not verified for this server: the workspace-file mechanism is the one the OpenDesign row above verified, but listing it would start chrome-devtools; `--additional-mcp-config` not verified |
| Muse Code | No on-demand route documented; `./install` removes a user-level `chrome-devtools` from `~/.config/muse/settings.json`. | not verified |

Versions checked: Claude Code 2.1.319, Codex 0.167.0, Grok 1.0.77, OpenCode 2.2.6,
Antigravity 1.5.3, Copilot CLI 1.0.107. The commands above were checked before the
guard prefix (2026-12-06) and the prefix itself was not re-run in these harnesses; the
Claude entries are covered by `tests/test-chrome-focus-guard.sh` (fake `npx`), the
OpenCode and Codex definitions by `tests/test-browser-mcp.sh`.

`chrome-devtools-headless` is the same pinned server on port 9223 behind the same
command, which only starts the browser there (nothing to raise): in
`claude/browser-mcp.json` and `opencode/opencode.jsonc` (`disabled: true`). Codex gets
only the 9222 browser for now (its unguarded `chrome-devtools`, off by default):
`codex/config.toml` has no `chrome-devtools-headless` and no guard. For the other
harnesses use the rows above with `:9223`.

#### Recording (opt-in)

Ask the ae lead for a seat **with recording**, or use
`ae spawn <name> --using sonnet55x-rec ...` inside an ae session. The Claude
profiles `sonnet55x-rec`, `sonnet55x-p-rec` and `opus55h-mic-rec` enable both
servers. `sol62h-rec` enables Chrome DevTools only. The profiles live in
`~/.ae/config`. Run `./install` to link their launcher, MCP config and prompt.
The launcher needs Python 3 and `npx`. The Chrome recording guard uses Node.js.
Chrome DevTools MCP 1.14.0 is the recording pilot. The base browser profiles
keep 1.8.0 until after the pilot.

Both servers write under
`~/.local/share/ae/recordings/<UTC yyyymmddTHHMMSSZ>-<session>-<seat>-<pid>/`.
The root and launch directories have mode `0700`. Each recording launch
prunes matching directories whose launch time is more than 14 days old.
Playwright saves one 4 fps WebM per tab from an isolated headless browser.
Sign-ins from other Playwright sessions are unavailable in that browser.
Call `browser_close` or exit cleanly to finalize the WebMs.

Chrome DevTools attaches to the automation Chrome on port 9222. The agent
calls `screencast_start` with the explicit `pageId` for each tab it opens
and omits `filePath`. Chrome saves a 4 fps MP4 (AV1) in a unique subdirectory.
The agent calls `screencast_stop` with that `pageId` before closing the tab
or reporting. The Claude profiles supply these instructions. For
`sol62h-rec`, include the instructions in the task prompt because Codex
requires trust for a profile-supplied startup hook. A hard kill or an
unstopped Chrome screencast can leave an unfinished clip.

The Chrome recording guard authorizes both screencast calls using the explicit
`pageId` from a successful `new_page` in that seat. It refuses recording if it
cannot verify the handshake or attribute the tab. It rejects `filePath` and
lets Chrome generate the initial destination under the private launch directory.
The guarded server disables automatic configuration discovery and pins page ID
routing and the native recorder. The stdio guard limits frames to 16 MiB from
the client and 32 MiB from the server, where private structured results can
repeat the public text. Each direction allows 1,024 live requests. Cancelled
requests release that capacity. The guard reserves their IDs until any late
reply arrives. Invalid frames or exhausted limits end the connection. Each
direction can reserve 65,536 cancelled IDs and 4 MiB of string ID data.

The launch directory also holds both servers' default tool output. Chrome
DevTools accepts additional file roots from the MCP client for ordinary tools.
The guard covers the two MCP screencast tools and their initial output path.
Host commands and other processes running as your user can contact Chrome and
move files directly. Blocking that access requires OS isolation and control of
browser access.
[Chrome DevTools MCP 1.14.0 source](https://github.com/ChromeDevTools/chrome-devtools-mcp/blob/8dd516e3de26ee159a51dae2f3ed58db92ced72a/src/index.ts#L334-L348)

Recordings can contain sign-in forms, tokens in URLs and customer data.
Keep clips and exports local, outside Git, PRs and uploads. Use a `-web`
profile to browse with recording off. Close recording seats before deleting
`~/.local/share/ae/recordings/` to clear saved clips.

For a local GIF on demand, use Playwright's cached FFmpeg to extract PNGs
from a WebM and ImageMagick to assemble them at 250 ms per frame. This
example uses the macOS cache from Playwright MCP 0.0.84.

```sh
(
  set -eu
  umask 077
  clip="/absolute/path/to/recording.webm"
  frames=$(mktemp -d "${clip%/*}/gif-frames.XXXXXX")
  trap 'rm -r "$frames"' EXIT
  "$HOME/Library/Caches/ms-playwright/ffmpeg-1013/ffmpeg-mac" \
    -hide_banner -i "$clip" -vsync 0 -c:v png "$frames/%04d.png"
  magick -delay 25 "$frames"/*.png -loop 0 -layers Optimize "${clip%.webm}.gif"
)
```

#### Rust language server: off by default

The `rust-analyzer-lsp@claude-plugins-official` plugin stays installed but is
off in every Claude home (2026-11-10: every Claude agent that touched a Rust
repo started its own `rust-analyzer`, two of them at 96 % and 85 % CPU).
`claude/settings.json` sets the plugin to `false`. `./install` renders that value
into `settings.json` in `~/.claude-p`, `~/.claude-m` and `~/.claude-mic`, replacing a
runtime toggle there (the overwrite rule above), and `~/.claude/settings.json`
is a link to the same file. The change reaches new sessions only: a running
`rust-analyzer` keeps running until its session ends.

A seat that wants Rust diagnostics and code navigation opts in per launch:

```bash
claude --settings=$HOME/.config/ae/rust-lsp.settings.json
```

`./install` links `claude/rust-lsp.settings.json` to that path. The file holds
only the `enabledPlugins` entry set to `true`. Keep the `=`, as for `--mcp-config`
above. `--settings` adds to the user and project settings and wins on the one key
it sets. The ae profiles have no opt-in twin yet; that is an open decision.
Do not enable the plugin with `claude plugin enable`: it writes the user-scope
settings file, which for plain `claude` is the tracked `claude/settings.json`
(the write goes through the link and dirties the working tree), and the next
`./install` reverts it in the other two homes.

Checked on Claude Code 2.1.322 in a throwaway `CLAUDE_CONFIG_DIR` (plugin state
copied, settings rendered from the tracked file) and a scratch `cargo new` crate:

| Check | Result |
|---|---|
| `claude plugin list`, default | `Status: ✘ disabled` |
| `claude --settings=… plugin list` | `Status: ✔ enabled` with the note that the flag settings override the user setting |
| `--debug-file` of a start that stops at the login check (no model call) | default: `Total LSP servers loaded: 0`; opt-in: `Loaded 1 LSP server(s) from plugin: rust-analyzer-lsp` |
| User settings still apply next to `--settings` | `claude auto-mode config` still shows a user `autoMode` object (two keys) and `claude mcp list` still honours the user `disabledMcpjsonServers` and `enableAllProjectMcpServers`, in both modes |
| The server starts only when used | one `claude -p` turn on the claude-p login with `--setting-sources project,local --settings=…`: a new `rust-analyzer` process with the crate as its working directory started under that run; none for the crate existed before it (three unrelated ones from other sessions were running and stayed unchanged) |

Not verified: an interactive session, the plain `~/.claude` and `~/.claude-mic`
logins, and two `--settings` flags in one launch.

## Automatic harness updates

`scripts/harness-update.sh` updates installed Claude Code, Codex, GitHub Copilot CLI, Antigravity
(`agy`), Grok, and OpenCode CLIs. Each tool is isolated: one failed update does
not skip the rest. It runs daily at 06:30 local time and writes dated logs to
`~/.local/state/harness-update/` (last 14 retained).

```bash
# Inspect current and latest versions without changing anything
scripts/harness-update.sh --check

# Update everything installed, or one tool
scripts/harness-update.sh
scripts/harness-update.sh --only codex

# Report instruction files and profile settings that drifted from their rendered source
scripts/harness-update.sh --only contract
scripts/harness-update.sh --only settings
```

`contract` is a step, not a CLI: it runs `render-contract.sh --check` and names
any target that no longer matches. `settings` does the same for the claude-p,
claude-m and claude-mic profile settings with `render-claude-settings.sh --check`; a legacy
symlink alone reports `SKIP`. Neither renders — `./install` does that.

`ae` is excluded by default because session glue is version-pinned. Its
checksum-verified upgrader remains opt-in and requires an explicit calver:

```bash
AE_VERSION=YYYY.M.D scripts/harness-update.sh --include-ae
```

On macOS, `./install` links and loads the launch agent. Reload or unload it with:

```bash
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/at.clemens.harness-update.plist"
launchctl bootout gui/$(id -u)/at.clemens.harness-update
```

On Linux with systemd, `./install` links and enables the user timer. WSL
installations without systemd skip it.

```bash
systemctl --user daemon-reload
systemctl --user enable --now harness-update.timer
```

Native installers replace versioned files atomically, so already-running CLI
processes keep their old executable until restarted. On macOS, OpenCode is
updated in the mise-managed Node LTS global; Linux also supports the default
fnm/nvm Node alias. Switching Node versions leaves that global install behind
and requires reinstalling it for the new version.
