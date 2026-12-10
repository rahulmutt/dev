#!/usr/bin/env bash
#
# Tests for scripts/nix-update.sh.
#
# nix and curl are stubs: each nix lives at <store>/<name>-nix-<version>/bin/nix
# like the real one, keeps the profile as a JSON file that `profile list
# --json` prints and `profile remove`/`profile add` edit, and records every call.
# So these tests never touch the network or a real Nix store. The real swap was
# also run once by hand against a throwaway profile.
#
# Run directly, or via `mise run test`.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
NIX_UPDATE="$REPO_ROOT/scripts/nix-update.sh"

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
assert_eq() {
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3"; printf '    expected:\n%s\n    got:\n%s\n' "$2" "$1"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

STORE="$WORK/store"
OLD="$STORE/aaa-nix-2.35.2"
NEW="$STORE/bbb-nix-2.36.0"
REV=4d32be5ef474bfdd57d7074c70e61e1f029b62af
URL="https://github.com/NixOS/nixpkgs/archive/$REV.tar.gz"
OLD_URL="https://github.com/NixOS/nixpkgs/archive/4feb8eb8bf30f323a8a5d285f14ee51d6a7197b1.tar.gz"

# --- stubs ------------------------------------------------------------------
# FAIL_BUILD=1 fails `nix build`; FAIL_ADD=<glob> fails `profile add` of a
# matching installable.
for d in "$OLD" "$NEW"; do
    mkdir -p "$d/bin"
    cat > "$d/bin/nix" <<'EOF'
#!/usr/bin/env bash
ver="$(basename "$(dirname "$(dirname "$(readlink -f "$0")")")")"
ver="${ver##*-}"
echo "nix-$ver $*" >> "$CALLS"
case "$1 ${2:-}" in
    "--version ") echo "nix (Nix) $ver" ;;
    "build --no-link") [ "${FAIL_BUILD:-0}" = 1 ] && exit 1; exit 0 ;;
    "profile list") cat "$STATE" ;;
    "profile remove")
        jq --arg n "$3" 'del(.elements[$n])' "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE" ;;
    "profile add")
        # shellcheck disable=SC2053 # FAIL_ADD is a glob on purpose
        [ -n "${FAIL_ADD:-}" ] && [[ "$3" == $FAIL_ADD ]] && exit 1
        case "$3" in
            *#devenv) jq --arg u "${3%#devenv}" '.elements.devenv = { originalUrl: $u, storePaths: [] }' "$STATE" ;;
            *) jq --arg p "$3" '.elements.nix = { storePaths: [$p] }' "$STATE" ;;
        esac > "$STATE.tmp" && mv "$STATE.tmp" "$STATE" ;;
esac
exit 0
EOF
    chmod +x "$d/bin/nix"
done

TOOLS="$WORK/tools"
mkdir -p "$TOOLS"
cat > "$TOOLS/curl" <<EOF
#!/bin/sh
echo "curl \$*" >> "\$CALLS"
[ "\${FAIL_CURL:-0}" = 1 ] && exit 22
cat <<'PATHS'
{
  x86_64-linux = "$NEW";
  aarch64-linux = "$NEW";
}
PATHS
EOF
chmod +x "$TOOLS/curl"

cat > "$WORK/Dockerfile" <<EOF
FROM debian:trixie-slim
ARG NIX_VERSION=2.36.0
# nixos-26.11
ARG NIXPKGS_REV=$REV
EOF

# profile <nix store path> [<devenv originalUrl>]: write the profile JSON.
profile() {
    if [ -n "${2:-}" ]; then
        jq -n --arg p "$1" --arg u "$2" '{ version: 3, elements: { nix: { storePaths: [$p] }, devenv: { originalUrl: $u, storePaths: [] } } }'
    else
        jq -n --arg p "$1" '{ version: 3, elements: { nix: { storePaths: [$p] } } }'
    fi > "$WORK/state.json"
}

# run_nix_update <nix on PATH> [VAR=value ...] -- [args...]
# Sets STATUS, CALLS_OUT, OUT (stdout and stderr) and PROFILE_OUT.
run_nix_update() {
    local nix="$1" envs=()
    shift
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift
    : > "$WORK/calls"
    rm -rf "${WORK:?}/bin" && mkdir -p "$WORK/bin" && ln -s "$nix/bin/nix" "$WORK/bin/nix"
    STATUS=0
    OUT="$(env -i PATH="$WORK/bin:$TOOLS:/usr/bin:/bin" CALLS="$WORK/calls" STATE="$WORK/state.json" \
        "${envs[@]}" bash "$NIX_UPDATE" "$@" 2>&1)" || STATUS=$?
    CALLS_OUT="$(cat "$WORK/calls")"
    PROFILE_OUT="$(jq -cS '.elements | map_values(.originalUrl // .storePaths[0])' "$WORK/state.json")"
}

echo "nix-update.sh tests"

echo
echo "test: nothing to do when nix and devenv match the pins"
profile "$NEW" "$URL"
run_nix_update "$NEW" -- "$WORK/Dockerfile"
assert_eq "$STATUS" 0 "exits 0"
assert_contains "$OUT" "nix 2.36.0 is current" "says nix is current"
assert_contains "$OUT" "devenv is current" "says devenv is current"
assert_not_contains "$CALLS_OUT" "profile remove" "touches nothing"
assert_not_contains "$CALLS_OUT" "store gc" "collects no garbage"
assert_not_contains "$CALLS_OUT" "curl" "fetches nothing"

echo
echo "test: an old nix is swapped for the pinned release, then old paths are deleted"
profile "$OLD" "$URL"
run_nix_update "$OLD" -- "$WORK/Dockerfile"
assert_eq "$STATUS" 0 "exits 0"
assert_contains "$CALLS_OUT" "curl -fsSL https://releases.nixos.org/nix/nix-2.36.0/fallback-paths.nix" "looks up the release's store paths"
assert_eq "$CALLS_OUT" "nix-2.35.2 profile list --json
nix-2.35.2 --version
curl -fsSL https://releases.nixos.org/nix/nix-2.36.0/fallback-paths.nix
nix-2.35.2 build --no-link $NEW
nix-2.35.2 profile remove nix
nix-2.36.0 profile add $NEW
nix-2.36.0 profile list --json
nix-2.36.0 profile list --json
nix-2.36.0 profile wipe-history
nix-2.36.0 store gc" \
    "fetches first, swaps with the new nix, then wipes history and collects garbage with it"
assert_eq "$PROFILE_OUT" "{\"devenv\":\"$URL\",\"nix\":\"$NEW\"}" "profile holds the new nix"

echo
echo "test: an old devenv is reinstalled from the pinned nixpkgs"
profile "$NEW" "$OLD_URL"
run_nix_update "$NEW" -- "$WORK/Dockerfile"
assert_eq "$STATUS" 0 "exits 0"
assert_contains "$CALLS_OUT" "$(printf 'nix-2.36.0 profile remove devenv\nnix-2.36.0 profile add %s#devenv' "$URL")" "swaps devenv"
assert_contains "$CALLS_OUT" "$(printf 'nix-2.36.0 profile wipe-history\nnix-2.36.0 store gc')" "then deletes what it replaced"
assert_eq "$PROFILE_OUT" "{\"devenv\":\"$URL\",\"nix\":\"$NEW\"}" "profile holds the new devenv"

echo
echo "test: a failed download leaves the profile alone"
profile "$OLD" "$URL"
run_nix_update "$OLD" FAIL_BUILD=1 -- "$WORK/Dockerfile"
assert_eq "$STATUS" 1 "exits 1"
assert_contains "$OUT" "fetching $NEW failed" "says why"
assert_not_contains "$CALLS_OUT" "profile remove" "removes nothing"
assert_eq "$PROFILE_OUT" "{\"devenv\":\"$URL\",\"nix\":\"$OLD\"}" "profile unchanged"

echo
echo "test: a failed nix install puts the old nix back"
profile "$OLD" "$URL"
run_nix_update "$OLD" FAIL_ADD="$NEW" -- "$WORK/Dockerfile"
assert_eq "$STATUS" 1 "exits 1"
assert_contains "$CALLS_OUT" "nix-2.35.2 profile add $OLD" "reinstalls the old nix"
assert_contains "$OUT" "installing nix 2.36.0 failed; kept 2.35.2" "says so"
assert_not_contains "$CALLS_OUT" "store gc" "collects no garbage"
assert_eq "$PROFILE_OUT" "{\"devenv\":\"$URL\",\"nix\":\"$OLD\"}" "profile holds the old nix again"

echo
echo "test: a failed devenv install puts the old devenv back"
profile "$NEW" "$OLD_URL"
run_nix_update "$NEW" FAIL_ADD="$URL#devenv" -- "$WORK/Dockerfile"
assert_eq "$STATUS" 1 "exits 1"
assert_contains "$CALLS_OUT" "nix-2.36.0 profile add $OLD_URL#devenv" "reinstalls the old devenv"
assert_not_contains "$CALLS_OUT" "store gc" "collects no garbage"
assert_eq "$PROFILE_OUT" "{\"devenv\":\"$OLD_URL\",\"nix\":\"$NEW\"}" "profile holds the old devenv again"

echo
echo "test: a profile without devenv only gets nix updated"
profile "$NEW"
run_nix_update "$NEW" -- "$WORK/Dockerfile"
assert_eq "$STATUS" 0 "exits 0"
assert_contains "$OUT" "devenv is not in the profile, skipping it" "says it skipped devenv"
assert_not_contains "$CALLS_OUT" "profile add" "installs nothing"

echo
echo "test: a Dockerfile without the pins is an error"
printf 'FROM debian:trixie-slim\n' > "$WORK/Dockerfile.bare"
profile "$NEW" "$URL"
run_nix_update "$NEW" -- "$WORK/Dockerfile.bare"
assert_eq "$STATUS" 1 "exits 1"
assert_contains "$OUT" "no NIX_VERSION or NIXPKGS_REV" "says which pins are missing"
assert_eq "$CALLS_OUT" "" "runs no nix"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
