#!/usr/bin/env bash
#
# Tests for scripts/install-agy-plugins.sh.
#
# `agy` is replaced with a stub that only records how it was called, so these
# tests never touch the network or a real agy install.
#
# Run directly, or via `mise run test`.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
INSTALL="$REPO_ROOT/scripts/install-agy-plugins.sh"

PASS=0
FAIL=0

# --- tiny assertion helpers -------------------------------------------------
ok()  { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

assert_eq() {
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3"; printf '    expected:\n%s\n    got:\n%s\n' "$2" "$1"; fi
}
assert_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then ok "$3"; else bad "$3 (missing '$2')"; fi
}
assert_status() {
    if [ "$STATUS" -eq "$1" ]; then ok "$2"; else bad "$2 (exited $STATUS)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- stub ---------------------------------------------------------------------
# Records each call; exits 1 when the call matches $AGY_FAIL_ON.
STUBS="$WORK/stubs"
mkdir -p "$STUBS"
cat > "$STUBS/agy" <<'EOF'
#!/bin/sh
echo "agy $*" >> "$CALLS"
case "$*" in *"${AGY_FAIL_ON:-<never>}"*) exit 1 ;; esac
EOF
chmod +x "$STUBS/agy"

# run_install <home> [args...]: sets STATUS, CALLS_OUT and STDERR_OUT.
run_install() {
    local home="$1"; shift
    local calls="$WORK/calls" err="$WORK/stderr"
    : > "$calls"
    STATUS=0
    env -i PATH="$STUBS:/usr/bin:/bin:$(dirname "$(command -v jq)")" CALLS="$calls" HOME="$home" \
        ${AGY_FAIL_ON:+AGY_FAIL_ON="$AGY_FAIL_ON"} bash "$INSTALL" "$@" >/dev/null 2>"$err" || STATUS=$?
    CALLS_OUT="$(cat "$calls")"
    STDERR_OUT="$(cat "$err")"
}

# new_home <dir> <plugins.json contents>
new_home() {
    mkdir -p "$1/.config/antigravity"
    printf '%s\n' "$2" > "$1/.config/antigravity/plugins.json"
}

echo "install-agy-plugins.sh tests"

echo
echo "test: installs every listed plugin, in order"
H="$WORK/h1"
new_home "$H" '{"plugins": ["https://github.com/o/a", "https://github.com/o/b"]}'
run_install "$H"
assert_status 0 "exits 0"
assert_eq "$CALLS_OUT" "$(printf 'agy plugin install https://github.com/o/a\nagy plugin install https://github.com/o/b')" "one install per plugin"

echo
echo "test: a failed plugin doesn't stop the rest, but fails the run"
AGY_FAIL_ON=o/a run_install "$H"
assert_status 1 "exits 1"
assert_contains "$CALLS_OUT" "agy plugin install https://github.com/o/b" "still installs the next plugin"
assert_contains "$STDERR_OUT" "installing https://github.com/o/a failed" "names the failed plugin"

echo
echo "test: an empty or absent plugin list installs nothing"
for list in '{"plugins": []}' '{}'; do
    H="$WORK/h-empty"
    new_home "$H" "$list"
    run_install "$H"
    assert_status 0 "exits 0 for $list"
    assert_eq "$CALLS_OUT" "" "no agy calls for $list"
done

echo
echo "test: no plugins.json fails"
mkdir -p "$WORK/h-none"
run_install "$WORK/h-none"
assert_status 1 "exits 1"
assert_contains "$STDERR_OUT" "no plugin list" "says why"

echo
echo "test: arguments are a usage error"
run_install "$H" --update
assert_status 2 "exits 2"
assert_eq "$CALLS_OUT" "" "installs nothing"

echo
echo "test: the repo's plugin list parses"
mkdir -p "$WORK/h-repo/.config"
cp -r "$REPO_ROOT/.config/antigravity" "$WORK/h-repo/.config/"
run_install "$WORK/h-repo"
assert_status 0 "exits 0"
assert_contains "$CALLS_OUT" "agy plugin install https://github.com/obra/superpowers" "installs superpowers"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
