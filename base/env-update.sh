#!/usr/bin/env bash
#
# env-update — update mise, the dotfiles, the toolchain, Nix and devenv, and
# the agent plugins, then run a command.
#
#   env-update                  # update, then exit
#   env-update claude --resume  # update, then exec `claude --resume`
#
# In order:
#   0. clone the dotfiles repo and, if its base/env-update.sh differs from this
#      script, exec that one instead, with the same arguments and the same
#      clone -- so env-update updates itself, not just what it runs
#   1. mise self-update
#   2. sync the clone's dotfiles (sync-dotfiles.sh, which shows each change and
#      asks before applying it)
#   3. mise upgrade --interactive --bump --minimum-release-age 0s
#   4. bring Nix and devenv to the repo's pins in base/Dockerfile, deleting
#      the versions they replace (nix-update.sh), if nix is installed
#   5. bring agy (Antigravity) to the repo's pin in base/Dockerfile
#      (install-agy.sh), installing it if missing
#   6. install and update the Claude, Codex, pi and agy plugins the (synced)
#      dotfiles declare, for each of those tools that is installed
#   7. check Codex hook trust: a plugin updated past what the repo pins can
#      leave its hook untrusted, which codex silently skips
#
# The sync comes before the upgrade because it replaces
# ~/.config/mise/config.toml with the repo's pins; the upgrade then bumps
# anything newer on top, rather than the sync undoing the bumps. Steps 2 and 4-7 run
# from the fresh clone, and step 0 makes this script the clone's too, so
# they all use the current scripts, not the image's. A
# failed or cancelled step only warns, so the wrapped command still runs
# offline.
#
# Overridable via environment:
#   DOTFILES_REPO    git URL to clone   (default: https://github.com/rahulmutt/dev.git)
#   DOTFILES_BRANCH  branch to clone    (default: main)
#
# Set by env-update for the copy it hands over to (step 0), not by hand:
#   ENV_UPDATE_CLONE  the clone's parent directory: reuse it, and own its
#                     cleanup, rather than cloning again or handing over again
set -euo pipefail

# Like post-create.sh, this may run without the image's ENV PATH
# (base/Dockerfile), e.g. under DevPod's Kubernetes provider.
export PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$HOME/.nix-profile/bin:$PATH"

REPO_URL="${DOTFILES_REPO:-https://github.com/rahulmutt/dev.git}"
REPO_BRANCH="${DOTFILES_BRANCH:-main}"

# step <description> <command...>: run it, warning instead of failing.
step() {
  local what="$1" status=0
  shift
  "$@" || status=$?
  if [ "$status" -ne 0 ]; then
    echo "env-update: ${what} failed (exit ${status}), continuing" >&2
  fi
  return "$status"
}

# tool_step <tool> <description> <command...>: step, skipped if <tool> is
# missing.
tool_step() {
  local tool="$1"
  shift
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "env-update: ${tool} not installed, skipping its plugins"
    return 0
  fi
  step "$@"
}

repo=""
if [ -n "${ENV_UPDATE_CLONE:-}" ]; then
  # Handed over from an older env-update, which already cloned.
  clone="$ENV_UPDATE_CLONE"
  unset ENV_UPDATE_CLONE
  trap 'rm -rf "$clone"' EXIT
  [ -d "$clone/dev" ] && repo="$clone/dev"
else
  clone="$(mktemp -d)"
  trap 'rm -rf "$clone"' EXIT
  if step "cloning ${REPO_URL}" git clone --quiet --depth 1 --branch "$REPO_BRANCH" "$REPO_URL" "$clone/dev"; then
    repo="$clone/dev"
    # Hand over to the clone's env-update if it changed, before doing anything
    # it might do differently. It reuses this clone and cleans it up; exec
    # skips this script's EXIT trap.
    if [ -f "$repo/base/env-update.sh" ] && ! cmp -s "${BASH_SOURCE[0]}" "$repo/base/env-update.sh"; then
      echo "env-update: running the newer env-update from ${REPO_BRANCH}"
      trap - EXIT
      ENV_UPDATE_CLONE="$clone" exec bash "$repo/base/env-update.sh" "$@"
    fi
  fi
fi

step "mise self-update" mise self-update || true

if [ -n "$repo" ]; then
  step "dotfiles sync" bash "$repo/scripts/sync-dotfiles.sh" || true
fi

step "toolchain upgrade" mise upgrade --interactive --bump --minimum-release-age 0s || true

if [ -n "$repo" ]; then
  # After the toolchain upgrade, which provides the jq it needs.
  if command -v nix >/dev/null 2>&1; then
    step "nix update" bash "$repo/scripts/nix-update.sh" "$repo/base/Dockerfile" || true
  else
    echo "env-update: nix not installed, skipping its update"
  fi
  step "agy update" bash "$repo/scripts/install-agy.sh" --from "$repo/base/Dockerfile" || true
  tool_step claude "claude plugin update" bash "$repo/scripts/install-claude-plugins.sh" --update || true
  tool_step codex "codex plugin update" bash "$repo/scripts/install-codex-plugins.sh" --update || true
  tool_step pi "pi package update" bash "$repo/scripts/install-pi-packages.sh" --update || true
  tool_step agy "agy plugin update" bash "$repo/scripts/install-agy-plugins.sh" || true
  if command -v codex >/dev/null 2>&1 &&
    ! step "codex hook trust check" bash "$repo/scripts/codex-hook-hashes.sh" --check; then
    echo "env-update: to re-trust, paste the output of scripts/codex-hook-hashes.sh (from a checkout) into ~/.codex/config.toml" >&2
  fi
fi

# exec skips the EXIT trap, so clean up first.
rm -rf "$clone"
trap - EXIT

if [ "$#" -gt 0 ]; then
  exec "$@"
fi
