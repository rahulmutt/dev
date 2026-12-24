# dev

A batteries-included [Dev Container](https://containers.dev/) image for everyday
development, published to `ghcr.io/rahulmutt/dev`.

It ships a Debian (trixie) base with a curated toolchain, AI coding agents, and
sensible dotfiles already in place, so a fresh container is ready to work in.

## Usage

Point your Dev Container at the published image. A minimal
`.devcontainer/devcontainer.json`:

```jsonc
{
  "name": "dev",
  "image": "ghcr.io/rahulmutt/dev:sha-c6a8c12",
  "workspaceFolder": "/workspace",
  "remoteUser": "dev",
  "postCreateCommand": "post-create.sh"
}
```

Works with VS Code Dev Containers, [DevPod](https://devpod.sh/), GitHub
Codespaces, or any other [`devcontainer`](https://containers.dev/) runtime.

### Image tags

Every commit on `main` whose CI build passes (the green check mark) is published
to GHCR and can be pulled by any OCI-compatible container runtime — Docker,
Podman, containerd/nerdctl, etc. Images are multi-arch (`linux/amd64` and
`linux/arm64`). Two tags are produced per build:

- `ghcr.io/rahulmutt/dev:latest` — the most recent successful `main` build.
- `ghcr.io/rahulmutt/dev:sha-<short-sha>` — a specific commit (e.g.
  `sha-c6a8c12`), pinned and immutable.

```sh
docker pull ghcr.io/rahulmutt/dev:latest
podman pull ghcr.io/rahulmutt/dev:sha-c6a8c12
```

Pin to a `sha-` tag for reproducible environments; use `latest` to track the tip
of `main`.

The toolchain, Nix, devenv and the tmux/nvim plugins are all installed when the
image is built, so a new container is ready immediately. The `post-create.sh`
step (baked into the image) only trusts and installs the workspace's own
`mise.toml`, if it has one.

## What's inside

- **Base:** Debian trixie, non-root `dev` user with passwordless `sudo`, UTF-8
  locale, `nvim` as `$EDITOR`, Chromium for headless browser use.
- **Toolchain** (managed by a user-installed [mise](https://mise.jdx.dev/), see
  `.config/mise/config.toml`): ripgrep, fd, fzf, jq, bat, glow, btop, lazygit,
  gh, tmux, tree-sitter, neovim, node, bun, python, dprint, ttyd.
- **Nix + devenv:** single-user [Nix](https://nixos.org/) and
  [devenv](https://devenv.sh/), always installed.
- **AI coding agents:** [pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent),
  [claude](https://www.npmjs.com/package/@anthropic-ai/claude-code),
  [codex](https://www.npmjs.com/package/@openai/codex), opencode, and
  Google's [Antigravity CLI](https://antigravity.google/) (`agy`) — plus
  `codeburn`, `skills`, `vsync`, and `nono`.
- **Dotfiles:** preconfigured `.claude`, `.codex`, `.config`, `.gemini`, `.pi`,
  and `.tmux.conf`.
- **Claude plugins:** superpowers, ponytail, devkit, impeccable, claude-hud
  (the status line), chrome-devtools-mcp and a few official ones, installed at
  build time from `.claude/settings.json` by `scripts/install-claude-plugins.sh`.
  Ponytail starts off (`.config/ponytail/config.json`); turn it on per session
  with `/ponytail`. Its band above the prompt is hidden (`.claude/.ponytail-band`);
  `/ponytail band` shows it.
  The settings also hide commit/PR attribution (including the newer
  `Claude-Session` trailer), turn off the feedback survey, spinner tips and the self-updater (mise pins claude; update with
  `env-update claude`). `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` is set too,
  which also hides release notes and turns off telemetry, error reporting,
  feature flags, Remote Control, cloud sessions (`/code-review ultra`),
  artifact publishing, DesignSync and claude.ai-hosted plugins. Plugins from
  GitHub marketplaces, which is all of the above, still install and update. LSP plugin recommendations are off via
  `lspRecommendationDisabled` in `~/.claude.json`, which the image sets — it is
  global config, not a dotfile, so syncing the dotfiles doesn't carry it.
  The default model is Fable. `autoCompactWindow` is 400000, and the top-level
  setting applies to every model: on the current 1M-context ones (Fable, Opus,
  Sonnet, Haiku) auto-compaction runs at about 367k tokens (the window minus Claude's
  33k buffer), and a 200k model stays capped at its own window. Claude's
  default is about 400k on those models too, but it can run on to 1M, for
  example in a resumed long conversation; the explicit value doesn't. Every
  turn re-sends the whole context, so a long session at 900k costs more than
  twice as much per turn as one at 400k against the plan limits. `/autocompact`
  changes it, but saves the value under `modelSettings` for the current model
  only, where it beats the top-level value; `validate-config.sh` fails if such
  an entry is synced into the dotfiles. Values under 100000 are ignored.
  `idleCompaction` is on, which is also Claude's default: a conversation over
  200k tokens that sits idle for about an hour is compacted before its prompt
  cache expires, so the next message doesn't re-send it all uncached.
  `cleanupPeriodDays` is 36500 (100 years), so transcripts in
  `~/.claude/projects/` are effectively never deleted; Claude has no "never"
  value, and its default is 30 days.
- **Claude status line:** claude-hud, via `.claude/statusline.sh`, showing
  context use as a percentage and as tokens against the 400k auto-compact
  window (`display.autoCompactWindow` in claude-hud's config, which must match
  `autoCompactWindow` in the settings), prompt-cache hit rate and expiry, and the 5-hour, weekly and
  per-model weekly (e.g. Fable) plan limits. Claude only passes the status line
  the first two windows, so `.claude/usage-snapshot.sh` reads the rest from the
  claude.ai usage endpoint with your existing login and writes
  `~/.cache/claude-hud/usage.json`; the status line refreshes it in the
  background when it is over 2 minutes old. That endpoint is undocumented, so
  if it changes the per-model windows just disappear. It needs a file-based
  login (`~/.claude/.credentials.json`), so it does nothing on macOS. Because
  this repo's `.claude/settings.json` is also project settings when you run
  Claude in a checkout, sync the dotfiles first or the status line is blank.
- **Codex plugins:** superpowers, ponytail, devkit and impeccable, installed at build time
  from `.codex/config.toml`, with their hooks pre-trusted there (no `/hooks`
  step). When a plugin changes a hook, its pinned hash goes stale and codex
  stops running it; the daily env-bump PR refreshes the `[hooks.state]` block,
  and CI's devpod check fails on a stale one. To refresh by hand, paste the
  output of `scripts/codex-hook-hashes.sh`.
- **Antigravity (`agy`) plugins:** superpowers, ponytail, devkit and impeccable,
  installed at build time from `.config/antigravity/plugins.json`, plus
  chrome-devtools-mcp (headless, on the image's Chromium) as an MCP server. See
  [Antigravity](#antigravity-agy).

## Syncing the dotfiles to your own machine

You don't need the container to use these dotfiles. The repo ships a sync tool
that copies the tracked dotfiles (`.claude`, `.codex`, `.config`, `.gemini`,
`.pi`, `.tmux.conf`) into your home directory.

It is safe by design: for each file it compares the SHA-256 of the repo copy
against the one already on your system, skips anything identical, and — before
replacing a file that differs — backs the existing one up next to the original
as `<file>.bak.<timestamp>`. Because it only ever syncs git-tracked files,
anything ignored by `.gitignore` (credentials such as `.pi/agent/auth.json`,
installed packages) is never touched.

### One-line install

Clone into a temp directory, sync, and clean up — all in one go:

```sh
curl -fsSL https://raw.githubusercontent.com/rahulmutt/dev/main/scripts/install.sh | sh
```

Preview first without changing anything, or skip the confirmation prompt, by
passing flags through after `-s --`:

Show what would change, modify nothing:

```sh
curl -fsSL https://raw.githubusercontent.com/rahulmutt/dev/main/scripts/install.sh | sh -s -- --dry-run
```

Syncing `.claude/settings.json`, `.codex/config.toml`,
`.pi/agent/settings.json` and `.config/antigravity/plugins.json` only declares
the plugins. Fetch them (add `--update` to the first three to also update
installed ones; the agy script always reinstalls, which is how agy updates)
with:

```sh
scripts/install-claude-plugins.sh
scripts/install-codex-plugins.sh
scripts/install-pi-packages.sh
scripts/install-agy-plugins.sh
```

Apply without the interactive prompt:

```sh
curl -fsSL https://raw.githubusercontent.com/rahulmutt/dev/main/scripts/install.sh | sh -s -- --yes
```

### From a local checkout

If you already have the repo cloned, run the sync script directly:

```sh
scripts/sync-dotfiles.sh            # preview the diffs, then confirm
scripts/sync-dotfiles.sh --dry-run  # preview only, change nothing
scripts/sync-dotfiles.sh --quiet    # just list the files, no diffs
scripts/sync-dotfiles.sh --verbose  # also list the unchanged files by name
scripts/sync-dotfiles.sh --yes      # apply without the prompt
scripts/sync-dotfiles.sh --home DIR # sync into a different target directory
```

By default the sync prints a unified diff of every file it will create or
update, so you can review the exact changes before confirming. Pass `--quiet`
(`-q`) to suppress the diffs and just list the affected files, or `--verbose`
(`-v`) to additionally list the unchanged files by name. Combine the default
output with `--dry-run` to inspect the diffs without touching anything:

```sh
scripts/sync-dotfiles.sh --dry-run
```

The one-line installer forwards these flags too, e.g.:

```sh
curl -fsSL https://raw.githubusercontent.com/rahulmutt/dev/main/scripts/install.sh | sh -s -- --dry-run
```

## Configuration

### Nix and devenv

Both are always installed. The `INSTALL_NIX` and `INSTALL_DEVENV` variables
that used to opt into them are no longer needed; if set, `post-create.sh` just
prints a reminder to remove them.

### Toolchain versions

Pin or change tool versions by editing `.config/mise/config.toml`; the image
build runs `mise install` against it. Downloaded archives are kept in BuildKit
cache mounts (persisted across CI runners); a one-pin bump re-extracts most
tools from the cache, but re-downloads the bumped tool plus those whose mise
backends ignore caching (bun, python, neovim, and github: tools like vsync
and nono). The build also accepts an optional GitHub token, since mise makes
about 26 GitHub API calls and the unauthenticated limit is 60 per hour:
`docker build --secret id=github_token,env=GITHUB_TOKEN …`.

A daily workflow (`.github/workflows/env-bump.yaml`, running
`scripts/env-bump.sh`) bumps every pin to its latest release -- including the
mise, Nix and nixpkgs pins in `base/Dockerfile` -- and re-trusts the Codex
plugin hooks, then opens or refreshes a single `env-bump` PR whose
devpod checks prove the result still installs and validates.

Inside a container, `env-update [command…]` brings the whole environment up
to date, then execs the command if one is given (e.g. `env-update claude`):

1. Clones `main`. If its `base/env-update.sh` differs from the running one,
   hands over to it (same arguments, same clone), so `env-update` updates
   itself rather than staying at the image's version.
2. `mise self-update`.
3. Syncs the dotfiles from the clone (`sync-dotfiles.sh`, which shows each
   change and asks before applying it).
4. `mise upgrade --interactive --bump --minimum-release-age 0s`.
5. Brings Nix and devenv to `main`'s `NIX_VERSION` and `NIXPKGS_REV` in
   `base/Dockerfile` (`scripts/nix-update.sh`), so a container built from an
   older image catches up without a rebuild. A new Nix is fetched before the
   profile changes and the old one is put back if the swap fails. Whenever
   either moves, the profile's old generations are dropped and the store is
   garbage-collected, deleting the versions they replaced.
6. Installs and updates the plugins the dotfiles declare, for each of Claude,
   Codex, pi and agy that is installed (`scripts/install-claude-plugins.sh`,
   `install-codex-plugins.sh` and `install-pi-packages.sh`, each with
   `--update`, and `install-agy-plugins.sh`; pinned pi packages stay put).
7. Checks Codex hook trust: a plugin updated past the version `main` pinned
   trust for can leave a hook untrusted, which codex silently skips. It says
   how to re-trust if so.

The sync runs before the upgrade because it replaces
`~/.config/mise/config.toml` with the repo's pins; the upgrade then bumps
anything newer on top. Everything after step 1 runs from the clone, so it
uses the current scripts rather than the image's. A failed or cancelled step only warns.
`--bump` rewrites the container's copy of the config, not this repo's, and
`self-update` moves mise past the image's pinned version for that container.

### pi plugins

pi's plugins are declared in `.pi/agent/settings.json`:

```json
{
  "packages": [
    "npm:pi-web-access",
    "npm:pi-subagents",
    "git:github.com/obra/superpowers",
    "git:github.com/DietrichGebert/ponytail",
    "git:github.com/rahulmutt/devkit",
    "npm:@juicesharp/rpiv-ask-user-question",
    "npm:pi-hermes-memory",
    "npm:pi-dynamic-workflows@1.0.1"
  ]
}
```

The image installs them at build time (`pi install` per entry), so a new
container starts with them ready. To change the list, edit that file and
rebuild, or just restart pi — it installs any missing entries on its next
startup. No manual `pi install` step is needed.

The same file also turns on pi's built-in `codemode` tool (`"defaultTools":
["+codemode"]`), which lets the model script several tool calls in one step.

### Antigravity (agy)

mise installs the Antigravity CLI from its GitHub releases
(`antigravity-cli` in `.config/mise/config.toml`, the registry's name for
`aqua:google-antigravity/antigravity-cli`; it provides `agy`), so it is pinned,
bumped and upgraded like every other tool. Its own self-updater is off
(`AGY_CLI_DISABLE_AUTO_UPDATE=true` in `base/Dockerfile`) so it stays on the
pin. It is one ~340 MB binary, which the image now carries.

Sign in once per container with `agy login --no-browser` (it prints a URL to
open on your machine), or set `GEMINI_API_KEY` and `"modelProvider": "gemini"`
in its settings. Credentials are not dotfiles and are never synced.

What the dotfiles set up, mirroring the Claude and Codex configs:

- `.gemini/antigravity-cli/settings.json`: tools run without asking
  (`"toolPermission": "always-proceed"`, like Claude's `bypassPermissions` and
  Codex's `approval_policy = "never"` -- the container is the sandbox), and
  tips and the feedback survey are off.
- `.gemini/config/mcp_config.json`: chrome-devtools-mcp, headless and
  isolated, on the image's Chromium, with usage statistics off.
- `.config/antigravity/plugins.json`: the plugins, as GitHub URLs. agy keeps no
  list of its own, so `scripts/install-agy-plugins.sh` runs
  `agy plugin install` for each; agy accepts both Antigravity plugins and
  Claude Code ones, and reinstalling is its update. superpowers and ponytail
  ship native Antigravity plugins; devkit and impeccable install through
  agy's Claude-plugin support. claude-hud is Claude-only.

## Development

The repo's own dev tooling is declared in the root `mise.toml` (separate from
the home toolchain in `.config/mise/config.toml`). It pins `shellcheck` and
defines a few tasks:

```sh
mise run lint   # shellcheck every shell script
mise run test   # run the dotfiles-sync integration tests
mise run check  # lint + test

mise run validate-devpod  # build the image and check `devpod up` works on it
```

The integration tests in `scripts/tests/` exercise `sync-dotfiles.sh` against a
throwaway `$HOME`, covering the safe-backup behaviour (adjacent timestamped
backups, skipping identical files, never syncing git-ignored secrets).

`validate-devpod` (needs docker and [devpod](https://devpod.sh/); not part of
`check`, since it builds the image) hands the image to
`scripts/validate-devpod.sh`, which brings up a throwaway DevPod workspace on a
synthetic `devcontainer.json` — running the real `post-create.sh` on the built
image — then asserts the container is usable: the `dev` user with passwordless
sudo, the workspace source at `/workspace`, tmux and nvim plugins installed,
Nix and devenv working, and every tool in `.config/mise/config.toml` actually
executing (not merely resolving to a mise shim).

It also runs `scripts/validate-config.sh` in the image, which checks the
baked-in Claude, Codex, pi and agy dotfiles against the installed tools: each
tool accepts its settings (`claude doctor`, `codex doctor`), every declared
plugin and package resolves, Codex hook trust is current, and no settings
file names a versioned mise install path (use `installs/<tool>/latest/`).
`.claude/settings.json` must also be stored exactly as Claude writes it (key
order, migrated values), or every env-update would show it as changed.

CI runs the same script as a reusable workflow (`.github/workflows/devpod.yaml`),
once per architecture (`amd64`, `arm64`): on pull requests, and on
`main` as a gate in front of the GHCR push, so an image that cannot `devpod up`
is never published. Both architectures of the published manifest are booted on
native runners, so nothing is emulated. Each leg caches its build under a
per-architecture scope, which the push then reads, so it rebuilds neither. The
build's mise download cache is carried between runners with
`buildkit-cache-dance`; a one-pin bump re-downloads the bumped tool plus those
whose mise backends ignore caching (bun, python, neovim, and github: tools),
while everything else comes from the cache.

## ngrok

The image does not ship the [ngrok](https://ngrok.com/) agent, and does not
install it. These are traffic policy files for an agent you install yourself,
wherever you run it:

- `ngrok/traffic-policy-google.yaml`
- `ngrok/traffic-policy-token-whitelist.yaml`

Use one with:

```sh
ngrok http <port> --traffic-policy-file=ngrok/<policy>.yaml
```
