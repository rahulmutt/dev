#!/usr/bin/env bash
#
# validate-config.sh — check the home dotfiles against the installed tools.
#
# Validates ~/.claude/settings.json, ~/.codex/config.toml,
# ~/.pi/agent/settings.json and agy's (Antigravity's) settings, MCP config and
# plugin list: no versioned mise install paths, each tool accepts its
# settings, and every declared plugin and package resolves.
# Read-only: plugin installs happen in scratch HOMEs.
#
# Every check runs even if an earlier one failed, so one run reports
# everything. Exits 1 if any check failed. Needs no Claude or Codex login, but
# does need the network (plugin installs clone their marketplaces).
#
# Usage:
#   scripts/validate-config.sh
#
# Run in the built image by scripts/validate-devpod.sh.

set -uo pipefail  # no -e: a failing check must not stop the others

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CODEX_HOOK_HASHES="${CODEX_HOOK_HASHES:-$SCRIPT_DIR/codex-hook-hashes.sh}"

CLAUDE_SETTINGS="$HOME/.claude/settings.json"
CODEX_CONFIG="${CODEX_HOME:-$HOME/.codex}/config.toml"
PI_SETTINGS="$HOME/.pi/agent/settings.json"
AGY_SETTINGS="$HOME/.gemini/antigravity-cli/settings.json"
AGY_MCP="$HOME/.gemini/config/mcp_config.json"
AGY_PLUGINS="$HOME/.config/antigravity/plugins.json"

# Marketplaces another tool wires up locally, not installable from GitHub:
# nono's packs (always-further/nono-packs) set up always-further as a local
# directory marketplace. Plugins from these are skipped by name.
EXTERNAL_MARKETPLACES=(always-further)

# Resolve claude now, while HOME is the real one. On PATH it is a mise shim,
# which finds its version through $HOME/.config/mise, and the checks below
# swap HOME for a scratch dir, so a bare `claude` there has no version set.
CLAUDE_BIN="$(mise which claude 2>/dev/null || command -v claude || echo claude)"

SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT

failures=0
pass() { echo "  ok    $*"; }
fail() { echo "  FAIL  $*"; failures=$((failures + 1)); }
skip() { echo "  skip  $*"; }
detail() { sed 's/^/          /'; }

# need <file>: fail and return 1 if it doesn't exist.
need() {
    [ -f "$1" ] && return 0
    fail "$1 is missing"
    return 1
}

# A settings file must not name a versioned mise install path: it breaks the
# moment the tool is bumped. Point at installs/<tool>/latest/ instead, which
# mise keeps as a symlink to the installed version. Major/minor symlinks
# (installs/node/26) still drift on a major bump, so they count as versioned.
check_pinned_paths() {
    local f hits
    for f in "$CLAUDE_SETTINGS" "$CODEX_CONFIG" "$PI_SETTINGS" "$AGY_SETTINGS" "$AGY_MCP"; do
        need "$f" || continue
        hits="$(grep -noE 'mise/installs/[^/"]+/[0-9][^/" ]*' "$f" || true)"
        if [ -n "$hits" ]; then
            fail "${f#"$HOME"/} names a versioned mise install path; use installs/<tool>/latest/"
            printf '%s\n' "$hits" | detail
        else
            pass "${f#"$HOME"/}: no versioned mise install paths"
        fi
    done
}

# claude_doctor <home>: print `claude doctor` output for that HOME. Run from a
# scratch dir so no project settings are mixed in. It exits 0 even when it
# finds invalid settings, so callers match its output.
claude_doctor() {
    local dir
    dir="$(mktemp -d -p "$SCRATCH")"
    (cd "$dir" && HOME="$1" "$CLAUDE_BIN" doctor </dev/null 2>&1) || true
}

# Claude validates settings against its own schema, for the version installed.
# The canary guards the output match: if a claude bump rewords "Invalid
# settings", the canary stops matching and this fails instead of passing
# forever.
check_claude_settings() {
    local canary out
    need "$CLAUDE_SETTINGS" || return

    canary="$SCRATCH/claude-canary"
    mkdir -p "$canary/.claude"
    echo '{"permissions": {"defaultMode": "notAMode"}}' >"$canary/.claude/settings.json"
    if ! claude_doctor "$canary" | grep -qF 'Invalid settings'; then
        fail "claude doctor did not report a known-invalid settings file (detection broken)"
        return
    fi

    out="$(claude_doctor "$HOME")"
    if printf '%s\n' "$out" | grep -qF 'Invalid settings'; then
        fail "claude rejects settings.json"
        printf '%s\n' "$out" | sed -n '/Invalid settings/,/^$/p' | detail
    else
        pass "claude accepts settings.json"
    fi
}

# claude ignores an autoCompactWindow outside 100000-1000000 without a word
# (claude doctor accepts it too), falling back to the model's full window.
check_claude_autocompact() {
    local v m
    need "$CLAUDE_SETTINGS" || return
    v="$(jq -r '.autoCompactWindow // empty' "$CLAUDE_SETTINGS")"
    if [ -z "$v" ] || [ "$v" = auto ]; then
        pass "claude autoCompactWindow ${v:-unset}"
    elif [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 100000 ] && [ "$v" -le 1000000 ]; then
        pass "claude autoCompactWindow $v"
    else
        fail "claude autoCompactWindow $v is outside 100000-1000000; claude ignores it"
    fi

    # /autocompact saves per model, and that entry beats the top-level value
    # for its model only -- so one synced in here would split the models.
    for m in $(jq -r '.modelSettings // {} | to_entries[] | select(.value | type == "object" and has("autoCompactWindow")) | .key' "$CLAUDE_SETTINGS"); do
        fail "claude modelSettings.$m.autoCompactWindow overrides autoCompactWindow for that model only; remove it"
    done
}

# claude rewrites settings.json whenever it saves a setting: its own key
# order, and some migrated values (model "opus" becomes "opus[1m]"). A file
# stored any other way shows up as a diff in every env-update sync. Disabling
# and re-enabling a plugin makes claude save without a real change, and needs
# no login.
check_claude_normalized() {
    local home plugin out
    need "$CLAUDE_SETTINGS" || return
    plugin="$(jq -r '.enabledPlugins // {} | to_entries | map(select(.value == true)) | .[0].key // empty' "$CLAUDE_SETTINGS")"
    if [ -z "$plugin" ]; then
        skip "claude normalized: no enabled plugin to round-trip"
        return
    fi

    home="$SCRATCH/claude-order"
    mkdir -p "$home/.claude"
    cp "$CLAUDE_SETTINGS" "$home/.claude/settings.json"
    if ! out="$(cd "$home" && HOME="$home" "$CLAUDE_BIN" plugin disable "$plugin" </dev/null 2>&1 &&
        HOME="$home" "$CLAUDE_BIN" plugin enable "$plugin" </dev/null 2>&1)"; then
        fail "claude normalized: could not round-trip $plugin"
        printf '%s\n' "$out" | detail
    elif cmp -s "$CLAUDE_SETTINGS" "$home/.claude/settings.json"; then
        pass "claude settings.json is stored as claude writes it"
    elif jq -S . "$CLAUDE_SETTINGS" | cmp -s - <(jq -S . "$home/.claude/settings.json"); then
        fail "claude reorders settings.json; store it in the order below"
        jq -r 'keys_unsorted | join(" ")' "$home/.claude/settings.json" | detail
    else
        fail "claude rewrites values in settings.json; store what it writes"
        diff "$CLAUDE_SETTINGS" "$home/.claude/settings.json" | detail
    fi
}

# Every enabled plugin installs, in a scratch HOME holding a copy of the
# settings, so the real ~/.claude is never touched.
check_claude_plugins() {
    local home out repo id market declared
    need "$CLAUDE_SETTINGS" || return

    home="$SCRATCH/claude-plugins"
    mkdir -p "$home/.claude"
    cp "$CLAUDE_SETTINGS" "$home/.claude/settings.json"

    for repo in $(jq -r '.extraKnownMarketplaces // {} | .[] | .source | select(.source == "github") | .repo' "$CLAUDE_SETTINGS"); do
        if out="$(cd "$home" && HOME="$home" "$CLAUDE_BIN" plugin marketplace add "$repo" </dev/null 2>&1)"; then
            pass "claude marketplace $repo"
        else
            fail "claude marketplace $repo"
            printf '%s\n' "$out" | detail
        fi
    done

    declared="$(jq -r '.extraKnownMarketplaces // {} | keys[]' "$CLAUDE_SETTINGS")"
    for id in $(jq -r '.enabledPlugins // {} | to_entries[] | select(.value == true) | .key' "$CLAUDE_SETTINGS"); do
        market="${id##*@}"
        if printf '%s\n' "${EXTERNAL_MARKETPLACES[@]}" | grep -qxF "$market"; then
            skip "claude plugin $id (marketplace $market is wired locally)"
            continue
        fi
        if ! printf '%s\n' "$declared" | grep -qxF "$market"; then
            fail "claude plugin $id: marketplace $market is not declared in extraKnownMarketplaces"
            continue
        fi
        if out="$(cd "$home" && HOME="$home" "$CLAUDE_BIN" plugin install "$id" </dev/null 2>&1)"; then
            pass "claude plugin $id"
        else
            fail "claude plugin $id"
            printf '%s\n' "$out" | detail
        fi
    done
}

# Every enabled plugin is installed and enabled in the real ~/.claude, as
# scripts/install-claude-plugins.sh leaves it at image build. Listed from a
# scratch dir so no project settings are mixed in.
check_claude_installed() {
    local list id market
    need "$CLAUDE_SETTINGS" || return
    list="$(cd "$SCRATCH" && "$CLAUDE_BIN" plugin list --json </dev/null 2>/dev/null)" || list='[]'
    for id in $(jq -r '.enabledPlugins // {} | to_entries[] | select(.value == true) | .key' "$CLAUDE_SETTINGS"); do
        market="${id##*@}"
        if printf '%s\n' "${EXTERNAL_MARKETPLACES[@]}" | grep -qxF "$market"; then
            continue
        fi
        if jq -e --arg id "$id" 'any(.[]?; .id == $id and .enabled == true)' <<<"$list" >/dev/null 2>&1; then
            pass "claude plugin $id installed"
        else
            fail "claude plugin $id not installed, enabled"
        fi
    done
}

# Codex validates config.toml as it loads it; `codex doctor --json` reports
# that as checks["config.load"], with unrecognized keys as a warning. Its exit
# status is 1 without a login, so only the report is used. A missing check or
# unparseable report fails rather than passing silently.
check_codex_config() {
    local report status
    need "$CODEX_CONFIG" || return
    report="$(cd "$SCRATCH" && codex doctor --json </dev/null 2>/dev/null)"
    status="$(jq -r '.checks["config.load"].status // "missing"' <<<"$report" 2>/dev/null)" || status=unparseable
    if [ "$status" = ok ]; then
        pass "codex accepts config.toml"
    else
        fail "codex config.load is $status"
        jq -r '.checks["config.load"] // {} | .summary // empty, (.. | strings | select(test("unrecognized|ignored")))' \
            <<<"$report" 2>/dev/null | sort -u | detail
    fi
}

# Print each [plugins."<id>"] in $CODEX_CONFIG with enabled = true.
codex_enabled_plugins() {
    awk '
        /^\[/ { id = "" }
        /^\[plugins\."[^"]+"\]/ {
            id = $0
            sub(/^\[plugins\."/, "", id)
            sub(/"\].*$/, "", id)
        }
        id != "" && /^enabled[ \t]*=[ \t]*true/ { print id }
    ' "$CODEX_CONFIG"
}

check_codex_plugins() {
    local list id
    need "$CODEX_CONFIG" || return
    list="$(cd "$SCRATCH" && codex plugin list 2>&1 || true)"
    for id in $(codex_enabled_plugins); do
        if printf '%s\n' "$list" | grep -E "^$id +installed, enabled" >/dev/null; then
            pass "codex plugin $id installed"
        else
            fail "codex plugin $id not installed, enabled"
        fi
    done
}

# Pinned trust hashes go stale when a plugin changes a hook; codex then
# silently stops running it. env-bump refreshes them daily.
check_codex_hooks() {
    local out
    need "$CODEX_CONFIG" || return
    if out="$(cd "$SCRATCH" && bash "$CODEX_HOOK_HASHES" --check 2>&1)"; then
        pass "codex hook trust ($out)"
    else
        fail "codex hook trust"
        printf '%s\n' "$out" | detail
    fi
}

# pi has no validator of its own (`pi list` exits 0 on invalid JSON), so check
# the shape this repo relies on: an object whose packages are strings.
check_pi_settings() {
    need "$PI_SETTINGS" || return
    if jq -e 'type == "object" and ((.packages // []) | type == "array" and all(type == "string"))' \
        "$PI_SETTINGS" >/dev/null 2>&1; then
        pass "pi settings.json"
    else
        fail "pi settings.json is not an object with a string-array packages list"
    fi
}

# Each declared package's install dir exists. A pinned source ends in
# @<version> or @<ref>; the install dir doesn't.
check_pi_packages() {
    local src pkg repo dir
    need "$PI_SETTINGS" || return
    for src in $(jq -r '.packages // [] | .[] | strings' "$PI_SETTINGS" 2>/dev/null); do
        case "$src" in
            npm:@*@*|npm:[!@]*@*) pkg="${src#npm:}"; dir="$HOME/.pi/agent/npm/node_modules/${pkg%@*}" ;;
            npm:*) dir="$HOME/.pi/agent/npm/node_modules/${src#npm:}" ;;
            git:*@*) repo="${src#git:}"; dir="$HOME/.pi/agent/git/${repo%@*}" ;;
            git:*) dir="$HOME/.pi/agent/git/${src#git:}" ;;
            *) fail "pi package $src has an unchecked source type"; continue ;;
        esac
        if [ -d "$dir" ]; then
            pass "pi package $src installed"
        else
            fail "pi package $src not installed at $dir"
        fi
    done
}

# agy has no settings validator either, and ignores what it doesn't know, so
# check the shapes: settings and the MCP config are objects, each MCP server
# has a command or a url, and the plugin list is a list of GitHub URLs.
check_agy_config() {
    if need "$AGY_SETTINGS"; then
        if jq -e 'type == "object"' "$AGY_SETTINGS" >/dev/null 2>&1; then
            pass "agy settings.json"
        else
            fail "agy settings.json is not a JSON object"
        fi
    fi
    if need "$AGY_MCP"; then
        if jq -e '.mcpServers | type == "object" and all(.[]; type == "object" and ((.command // .url // .serverUrl) | type == "string"))' \
            "$AGY_MCP" >/dev/null 2>&1; then
            pass "agy mcp_config.json"
        else
            fail "agy mcp_config.json needs an mcpServers object of servers with a command or url"
        fi
    fi
    if need "$AGY_PLUGINS"; then
        if jq -e '.plugins | type == "array" and all(type == "string" and test("^https://github\\.com/[^/]+/[^/]+$"))' \
            "$AGY_PLUGINS" >/dev/null 2>&1; then
            pass "agy plugins.json"
        else
            fail "agy plugins.json is not {\"plugins\": [\"https://github.com/<owner>/<repo>\", ...]}"
        fi
    fi
}

# Each listed plugin is installed, as scripts/install-agy-plugins.sh leaves it
# at image build: its repo name shows up in `agy plugin list`.
check_agy_plugins() {
    local list src name missing=0
    need "$AGY_PLUGINS" || return
    if ! list="$(cd "$SCRATCH" && agy plugin list </dev/null 2>&1)"; then
        fail "agy plugin list failed"
        printf '%s\n' "$list" | detail
        return
    fi
    for src in $(jq -r '.plugins // [] | .[] | strings' "$AGY_PLUGINS" 2>/dev/null); do
        name="${src%/}"
        name="${name##*/}"
        if printf '%s\n' "$list" | grep -qiwF -- "$name"; then
            pass "agy plugin $name installed"
        else
            fail "agy plugin $name not installed"
            missing=1
        fi
    done
    if [ "$missing" -eq 1 ]; then
        printf '%s\n' "$list" | detail
    fi
}

main() {
    echo "==> pinned paths"
    check_pinned_paths
    echo "==> claude"
    check_claude_settings
    check_claude_autocompact
    check_claude_normalized
    check_claude_plugins
    check_claude_installed
    echo "==> codex"
    check_codex_config
    check_codex_plugins
    check_codex_hooks
    echo "==> pi"
    check_pi_settings
    check_pi_packages
    echo "==> agy"
    check_agy_config
    check_agy_plugins

    if [ "$failures" -gt 0 ]; then
        echo "${failures} check(s) failed"
        exit 1
    fi
    echo "config OK"
}

main "$@"
