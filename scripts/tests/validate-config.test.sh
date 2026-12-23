#!/usr/bin/env bash
#
# Tests for scripts/validate-config.sh.
#
# claude, codex, agy and the codex hook check are replaced with stubs, and each test
# runs against a fixture HOME, so these tests never touch the network or the
# real dotfiles.
#
# Run directly, or via `mise run test`.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
VALIDATE="$REPO_ROOT/scripts/validate-config.sh"

PASS=0
FAIL=0

# --- tiny assertion helpers -------------------------------------------------
ok()  { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

assert_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then ok "$3"; else bad "$3 (missing '$2')"; fi
}
assert_not_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then bad "$3 (unexpected '$2')"; else ok "$3"; fi
}
assert_status() {
    if [ "$STATUS" -eq "$1" ]; then ok "$2"; else bad "$2 (exited $STATUS)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# jq is a mise tool here, not necessarily in /usr/bin.
JQ_DIR="$(dirname "$(command -v jq)")"

# --- stubs ------------------------------------------------------------------
STUBS="$WORK/stubs"
mkdir -p "$STUBS"

# claude: `doctor` reports invalid settings when the file under $HOME holds a
# known-bad marker (unless STUB_DOCTOR_BLIND is set, simulating a wording
# change); `plugin install` fails for $STUB_MISSING_PLUGIN; `plugin list --json`
# lists the fixture's plugins as installed, except $STUB_CLAUDE_PLUGIN_GONE.
cat > "$STUBS/claude" <<'EOF'
#!/bin/sh
echo "claude $*" >> "$CALLS"
case "$1" in
    doctor)
        if [ -z "${STUB_DOCTOR_BLIND:-}" ] && grep -qE 'notAMode|BADKEY' "$HOME/.claude/settings.json" 2>/dev/null; then
            printf 'Invalid settings\n- %s/.claude/settings.json > bad value\n\nOther stuff\n' "$HOME"
        fi
        exit 0 ;;
    plugin)
        if [ "$2" = install ] && [ "$3" = "${STUB_MISSING_PLUGIN:-}" ]; then
            echo "Plugin not found"; exit 1
        fi
        if [ "$2" = list ]; then
            for id in devkit@devkit-marketplace code-review@claude-plugins-official; do
                [ "$id" = "${STUB_CLAUDE_PLUGIN_GONE:-}" ] || printf '{"id":"%s","enabled":true}\n' "$id"
            done | jq -s .
        fi
        exit 0 ;;
esac
EOF

# codex: `doctor --json` reports config.load with $STUB_CODEX_STATUS (default
# ok; "missing" omits the check; "garbage" prints non-JSON) and, like the real
# one without auth, exits 1. `plugin list` lists superpowers unless
# STUB_CODEX_PLUGIN_GONE is set.
cat > "$STUBS/codex" <<'EOF'
#!/bin/sh
echo "codex $*" >> "$CALLS"
case "$1" in
    doctor)
        case "${STUB_CODEX_STATUS:-ok}" in
            missing) echo '{"checks":{}}' ;;
            garbage) echo 'not json' ;;
            *) printf '{"checks":{"config.load":{"status":"%s","summary":"config loaded","details":{"warnings":"Codex is ignoring 1 unrecognized configuration setting."}}}}\n' "${STUB_CODEX_STATUS:-ok}" ;;
        esac
        exit 1 ;;
    plugin)
        [ -z "${STUB_CODEX_PLUGIN_GONE:-}" ] && echo "superpowers@superpowers-dev    installed, enabled"
        exit 0 ;;
esac
EOF

# agy: `plugin list` prints the fixture's plugins, except $STUB_AGY_PLUGIN_GONE;
# it fails outright if STUB_AGY_LIST_FAILS is set.
cat > "$STUBS/agy" <<'EOF'
#!/bin/sh
echo "agy $*" >> "$CALLS"
if [ "$1 $2" = "plugin list" ]; then
    if [ -n "${STUB_AGY_LIST_FAILS:-}" ]; then echo "not logged in"; exit 1; fi
    for p in superpowers devkit; do
        [ "$p" = "${STUB_AGY_PLUGIN_GONE:-}" ] || echo "$p (installed)"
    done
fi
exit 0
EOF

cat > "$STUBS/hook-hashes" <<'EOF'
#!/bin/sh
echo "hook-hashes $*" >> "$CALLS"
if [ -n "${STUB_HOOKS_STALE:-}" ]; then echo "codex hooks not trusted" >&2; exit 1; fi
echo "all 1 codex hooks trusted"
EOF
chmod +x "$STUBS"/*

# make_home <dir>: a fixture HOME whose dotfiles all pass.
make_home() {
    local h="$1"
    mkdir -p "$h/.claude" "$h/.codex" "$h/.gemini/antigravity-cli" "$h/.gemini/config" "$h/.config/antigravity" "$h/.pi/agent/npm/node_modules/pi-foo" "$h/.pi/agent/git/github.com/o/r"
    cat > "$h/.claude/settings.json" <<'EOF'
{
  "statusLine": {"type": "command", "command": "/home/dev/.local/share/mise/installs/bun/latest/bin/bun x"},
  "enabledPlugins": {
    "devkit@devkit-marketplace": true,
    "code-review@claude-plugins-official": true,
    "nono@always-further": true,
    "off@devkit-marketplace": false
  },
  "extraKnownMarketplaces": {
    "claude-plugins-official": {"source": {"source": "github", "repo": "anthropics/claude-plugins-official"}},
    "devkit-marketplace": {"source": {"source": "github", "repo": "rahulmutt/devkit"}}
  }
}
EOF
    cat > "$h/.codex/config.toml" <<'EOF'
model = "gpt-5.5"

[plugins."superpowers@superpowers-dev"]
enabled = true

[plugins."disabled@x"]
enabled = false
EOF
    cat > "$h/.pi/agent/settings.json" <<'EOF'
{"packages": ["npm:pi-foo", "git:github.com/o/r"]}
EOF
    echo '{"toolPermission": "always-proceed"}' > "$h/.gemini/antigravity-cli/settings.json"
    echo '{"mcpServers": {"chrome-devtools": {"command": "npx", "args": ["-y", "chrome-devtools-mcp@latest"]}}}' \
        > "$h/.gemini/config/mcp_config.json"
    echo '{"plugins": ["https://github.com/obra/superpowers", "https://github.com/rahulmutt/devkit"]}' \
        > "$h/.config/antigravity/plugins.json"
}

# run_validate <home> [VAR=value ...]: sets STATUS, OUT and CALLS_OUT.
run_validate() {
    local home="$1"; shift
    : > "$WORK/calls"
    STATUS=0
    OUT="$(env -i HOME="$home" PATH="${SHIM_DIR:+$SHIM_DIR:}$STUBS:$JQ_DIR:/usr/bin:/bin" CALLS="$WORK/calls" \
        CODEX_HOOK_HASHES="$STUBS/hook-hashes" "$@" bash "$VALIDATE" 2>&1)" || STATUS=$?
    CALLS_OUT="$(cat "$WORK/calls")"
}

echo "validate-config.sh tests"

# --- clean fixture ------------------------------------------------------------
H="$WORK/clean"; make_home "$H"
run_validate "$H"
assert_status 0 "a clean HOME passes"
assert_contains "$OUT" "config OK" "reports success"
assert_not_contains "$OUT" "FAIL" "no failing checks"

# --- mise shim ----------------------------------------------------------------
echo
echo "test: claude is resolved before HOME is swapped (mise shim)"
H="$WORK/shim"; make_home "$H"
SHIM_DIR="$WORK/shim-bin"; mkdir -p "$SHIM_DIR"
# The shim only works under the real HOME, like a mise shim reading
# $HOME/.config/mise; `mise which claude` names the working stub.
cat > "$SHIM_DIR/claude" <<EOF
#!/bin/sh
if [ "\$HOME" != "$H" ]; then
    echo "mise ERROR No version is set for shim: claude"; exit 1
fi
exec "$STUBS/claude" "\$@"
EOF
cat > "$SHIM_DIR/mise" <<EOF
#!/bin/sh
[ "\$1 \$2" = "which claude" ] && echo "$STUBS/claude"
EOF
chmod +x "$SHIM_DIR/claude" "$SHIM_DIR/mise"
run_validate "$H"
assert_status 0 "passes with a HOME-sensitive claude shim"
assert_contains "$OUT" "config OK" "reports success"
assert_not_contains "$OUT" "No version is set" "never runs the shim under a swapped HOME"
SHIM_DIR=

# --- pinned-path drift ------------------------------------------------------
echo
echo "test: a versioned mise install path fails"
H="$WORK/drift"; make_home "$H"
sed -i 's|installs/bun/latest|installs/bun/1.4.2|' "$H/.claude/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "installs/bun/1.4.2" "names the offending path"
assert_contains "$OUT" "FAIL  .claude/settings.json" "labels the file relative to HOME"

echo
echo "test: a major-version symlink path also fails"
H="$WORK/major"; make_home "$H"
sed -i 's|installs/bun/latest|installs/node/26|' "$H/.claude/settings.json"
run_validate "$H"
assert_status 1 "exits 1 for installs/node/26"

# --- pi -----------------------------------------------------------------------
echo
echo "test: non-string pi packages fail"
H="$WORK/pi-bad"; make_home "$H"
echo '{"packages": ["npm:pi-foo", 3]}' > "$H/.pi/agent/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  pi settings.json" "pi settings check fails"

echo
echo "test: pi settings without packages pass"
H="$WORK/pi-none"; make_home "$H"
echo '{"quietStartup": "header"}' > "$H/.pi/agent/settings.json"
run_validate "$H"
assert_status 0 "exits 0"

echo
echo "test: a declared pi package that isn't installed fails"
H="$WORK/pi-missing"; make_home "$H"
rm -rf "$H/.pi/agent/npm/node_modules/pi-foo"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "pi package npm:pi-foo not installed" "names the package"

echo
echo "test: a missing settings file fails"
H="$WORK/no-pi"; make_home "$H"
rm "$H/.pi/agent/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "missing" "says the file is missing"

# --- claude settings ----------------------------------------------------------
echo
echo "test: claude doctor reporting invalid settings fails"
H="$WORK/claude-bad"; make_home "$H"
jq '.permissions = {"defaultMode": "BADKEY"}' "$H/.claude/settings.json" > "$WORK/s.json" && mv "$WORK/s.json" "$H/.claude/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  claude rejects settings.json" "claude settings check fails"
assert_contains "$OUT" "bad value" "prints the doctor's invalid-settings block"
assert_not_contains "$OUT" "Other stuff" "stops at the end of that block"

echo
echo "test: a doctor that no longer reports the canary fails as detection broken"
H="$WORK/blind"; make_home "$H"
run_validate "$H" STUB_DOCTOR_BLIND=1
assert_status 1 "exits 1"
assert_contains "$OUT" "detection broken" "says detection is broken"

# --- claude plugins -----------------------------------------------------------
echo
echo "test: claude plugins resolve in a scratch HOME"
H="$WORK/clean"
run_validate "$H"
assert_contains "$CALLS_OUT" "claude plugin marketplace add anthropics/claude-plugins-official" "adds the official marketplace"
assert_contains "$CALLS_OUT" "claude plugin marketplace add rahulmutt/devkit" "adds each declared marketplace"
assert_contains "$CALLS_OUT" "claude plugin install devkit@devkit-marketplace" "installs an enabled plugin"
assert_contains "$CALLS_OUT" "claude plugin install code-review@claude-plugins-official" "installs an official plugin"
assert_not_contains "$CALLS_OUT" "off@devkit-marketplace" "skips a disabled plugin"
assert_contains "$OUT" "skip  claude plugin nono@always-further" "skips the locally wired always-further marketplace"
assert_not_contains "$CALLS_OUT" "install nono@always-further" "never tries to install it"

echo
echo "test: a plugin that fails to install fails"
run_validate "$H" STUB_MISSING_PLUGIN=devkit@devkit-marketplace
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  claude plugin devkit@devkit-marketplace" "names the plugin"

echo
echo "test: an enabled plugin missing from the real HOME fails"
H="$WORK/clean"
run_validate "$H" STUB_CLAUDE_PLUGIN_GONE=devkit@devkit-marketplace
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  claude plugin devkit@devkit-marketplace not installed" "names the missing plugin"
assert_contains "$OUT" "ok    claude plugin code-review@claude-plugins-official installed" "still passes the installed one"

echo
echo "test: an out-of-range autoCompactWindow fails"
H="$WORK/autocompact"; make_home "$H"
for v in 400000 '"auto"'; do
    jq --argjson v "$v" '.autoCompactWindow = $v' "$H/.claude/settings.json" > "$WORK/s.json" && mv "$WORK/s.json" "$H/.claude/settings.json"
    run_validate "$H"
    assert_contains "$OUT" "ok    claude autoCompactWindow" "accepts $v"
done
jq '.autoCompactWindow = 40000' "$H/.claude/settings.json" > "$WORK/s.json" && mv "$WORK/s.json" "$H/.claude/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  claude autoCompactWindow 40000 is outside" "names the bad value"

echo
echo "test: a per-model autoCompactWindow fails"
H="$WORK/autocompact-model"; make_home "$H"
jq '.modelSettings = {"claude-fable-5-2": {"autoCompactWindow": 1000000}}' "$H/.claude/settings.json" > "$WORK/s.json" && mv "$WORK/s.json" "$H/.claude/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  claude modelSettings.claude-fable-5-2.autoCompactWindow overrides" "names the model"

echo
echo "test: a plugin from an undeclared marketplace fails"
H="$WORK/undeclared"; make_home "$H"
jq '.enabledPlugins["x@nowhere"] = true' "$H/.claude/settings.json" > "$WORK/s.json" && mv "$WORK/s.json" "$H/.claude/settings.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "marketplace nowhere is not declared" "says the marketplace is undeclared"

echo
echo "test: a failing check doesn't stop later checks"
H="$WORK/many"; make_home "$H"
sed -i 's|installs/bun/latest|installs/bun/1.4.2|' "$H/.claude/settings.json"
echo '{"packages": [3]}' > "$H/.pi/agent/settings.json"
run_validate "$H"
assert_contains "$OUT" "versioned mise install path" "first failure reported"
assert_contains "$OUT" "FAIL  pi settings.json" "later failure still reported"
assert_contains "$OUT" "2 check(s) failed" "both counted"

# --- codex --------------------------------------------------------------------
echo
echo "test: a codex config.load warning fails"
H="$WORK/clean"
run_validate "$H" STUB_CODEX_STATUS=warning
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  codex config.load is warning" "names the status"
assert_contains "$OUT" "unrecognized configuration setting" "prints codex's detail"

echo
echo "test: a codex report without config.load fails"
run_validate "$H" STUB_CODEX_STATUS=missing
assert_status 1 "exits 1"
assert_contains "$OUT" "codex config.load is missing" "missing is a failure, not a pass"

echo
echo "test: unparseable codex doctor output fails"
run_validate "$H" STUB_CODEX_STATUS=garbage
assert_status 1 "exits 1"
assert_contains "$OUT" "codex config.load is unparseable" "garbage is a failure"

echo
echo "test: an enabled codex plugin that isn't installed fails"
run_validate "$H" STUB_CODEX_PLUGIN_GONE=1
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  codex plugin superpowers@superpowers-dev" "names the plugin"
assert_not_contains "$OUT" "disabled@x" "ignores a disabled plugin"

echo
echo "test: stale codex hook trust fails"
run_validate "$H" STUB_HOOKS_STALE=1
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  codex hook trust" "hook check fails"
assert_contains "$CALLS_OUT" "hook-hashes --check" "runs the hook check"

# --- agy ----------------------------------------------------------------------
echo
echo "test: agy plugins are checked against agy plugin list"
H="$WORK/clean"
run_validate "$H"
assert_contains "$OUT" "ok    agy plugin superpowers installed" "an installed plugin passes"
assert_contains "$OUT" "ok    agy plugin devkit installed" "matched by repo name"
assert_contains "$OUT" "ok    agy mcp_config.json" "mcp config passes"

echo
echo "test: a listed agy plugin that isn't installed fails"
run_validate "$H" STUB_AGY_PLUGIN_GONE=devkit
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  agy plugin devkit not installed" "names the plugin"
assert_contains "$OUT" "superpowers (installed)" "prints what agy lists"

echo
echo "test: a failing agy plugin list fails"
run_validate "$H" STUB_AGY_LIST_FAILS=1
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  agy plugin list failed" "says so"
assert_contains "$OUT" "not logged in" "prints agy's output"

echo
echo "test: malformed agy config fails"
H="$WORK/agy-bad"; make_home "$H"
echo '[]' > "$H/.gemini/antigravity-cli/settings.json"
echo '{"mcpServers": {"x": {"args": []}}}' > "$H/.gemini/config/mcp_config.json"
echo '{"plugins": ["obra/superpowers"]}' > "$H/.config/antigravity/plugins.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  agy settings.json is not a JSON object" "settings shape"
assert_contains "$OUT" "FAIL  agy mcp_config.json" "server without a command"
assert_contains "$OUT" "FAIL  agy plugins.json" "plugin entry that isn't a GitHub URL"

echo
echo "test: a versioned mise path in agy's MCP config fails"
H="$WORK/agy-drift"; make_home "$H"
echo '{"mcpServers": {"x": {"command": "/home/dev/.local/share/mise/installs/node/26.1.0/bin/npx"}}}' > "$H/.gemini/config/mcp_config.json"
run_validate "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "FAIL  .gemini/config/mcp_config.json names a versioned" "names the file"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
