#!/usr/bin/env bash
#
# Tests for scripts/install-agy.sh.
#
# Downloads come from fixture tarballs over file://, so these tests never touch
# the network. The fixture "binary" is a shell script that prints its build.
#
# Run directly, or via `mise run test`.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
INSTALL="$REPO_ROOT/scripts/install-agy.sh"

PASS=0
FAIL=0

# --- tiny assertion helpers -------------------------------------------------
ok()  { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

assert_eq() {
    if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected '$2', got '$1')"; fi
}
assert_contains() {
    if printf '%s' "$1" | grep -qF -- "$2"; then ok "$3"; else bad "$3 (missing '$2')"; fi
}
assert_status() {
    if [ "$STATUS" -eq "$1" ]; then ok "$2"; else bad "$2 (exited $STATUS)"; fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

case "$(uname -m)" in
    x86_64) PLATFORM=linux-x64/cli_linux_x64 ;;
    *) PLATFORM=linux-arm/cli_linux_arm64 ;;
esac

# --- fixture downloads --------------------------------------------------------
# release <build> [file]: a tarball for <build> at the path Google uses,
# holding [file] (default: antigravity) as a script that prints the build.
DL="$WORK/dl"
release() {
    local build="$1" file="${2:-antigravity}" src="$WORK/src-$1"
    mkdir -p "$src" "$DL/$build/${PLATFORM%/*}"
    printf '#!/bin/sh\necho %s\n' "$build" > "$src/$file"
    chmod +x "$src/$file"
    tar -czf "$DL/$build/$PLATFORM.tar.gz" -C "$src" "$file"
}
release 1.5.29-111
release 1.5.30-222
release 1.5.31-333 not-antigravity

# run_install <home> <args...>: sets STATUS and OUT.
run_install() {
    local home="$1"; shift
    STATUS=0
    OUT="$(env -i PATH=/usr/bin:/bin HOME="$home" AGY_DOWNLOAD_BASE="file://$DL" \
        bash "$INSTALL" "$@" 2>&1)" || STATUS=$?
}

echo "install-agy.sh tests"

echo
echo "test: installs the build as ~/.local/bin/agy"
H="$WORK/home"
run_install "$H" 1.5.29-111
assert_status 0 "exits 0"
assert_eq "$("$H/.local/bin/agy")" "1.5.29-111" "agy is that build"
assert_eq "$(cat "$H/.local/share/agy/version")" "1.5.29-111" "records the build"

echo
echo "test: the same build again does nothing"
touch -d '2000-01-01' "$H/.local/bin/agy"
run_install "$H" 1.5.29-111
assert_status 0 "exits 0"
assert_contains "$OUT" "is current" "says so"
assert_eq "$(stat -c %Y "$H/.local/bin/agy")" "$(date -d '2000-01-01' +%s)" "leaves agy alone"

echo
echo "test: a new build replaces it"
run_install "$H" 1.5.30-222
assert_status 0 "exits 0"
assert_eq "$("$H/.local/bin/agy")" "1.5.30-222" "agy is the new build"
assert_eq "$(cat "$H/.local/share/agy/version")" "1.5.30-222" "records the new build"

echo
echo "test: a recorded build with no agy installs again"
rm "$H/.local/bin/agy"
run_install "$H" 1.5.30-222
assert_status 0 "exits 0"
assert_eq "$("$H/.local/bin/agy")" "1.5.30-222" "agy is back"

echo
echo "test: --from reads the Dockerfile's pin"
printf 'FROM x\nARG AGY_VERSION=1.5.29-111\nARG OTHER=1\n' > "$WORK/Dockerfile"
run_install "$WORK/home2" --from "$WORK/Dockerfile"
assert_status 0 "exits 0"
assert_eq "$("$WORK/home2/.local/bin/agy")" "1.5.29-111" "installs the pinned build"

echo
echo "test: --from a Dockerfile without the pin fails"
printf 'FROM x\n' > "$WORK/Dockerfile.none"
run_install "$WORK/home3" --from "$WORK/Dockerfile.none"
assert_status 1 "exits 1"
assert_contains "$OUT" "no AGY_VERSION" "says why"

echo
echo "test: a malformed build fails before downloading"
for v in 1.5.29 latest '1.5.29-111;rm'; do
    run_install "$WORK/home4" "$v"
    assert_status 1 "rejects '$v'"
done
if [ ! -e "$WORK/home4/.local/bin/agy" ]; then ok "installs nothing"; else bad "installs nothing"; fi

echo
echo "test: a build that doesn't exist fails, keeping the installed agy"
run_install "$H" 9.9.9-999
assert_status 1 "exits 1"
assert_contains "$OUT" "downloading" "says the download failed"
assert_eq "$("$H/.local/bin/agy")" "1.5.30-222" "old agy kept"
assert_eq "$(cat "$H/.local/share/agy/version")" "1.5.30-222" "old build still recorded"

echo
echo "test: a tarball without the antigravity binary fails"
run_install "$H" 1.5.31-333
assert_status 1 "exits 1"
assert_contains "$OUT" "no antigravity binary" "says why"
assert_eq "$("$H/.local/bin/agy")" "1.5.30-222" "old agy kept"

echo
echo "test: no arguments is a usage error"
run_install "$H"
assert_status 1 "exits 1"
assert_contains "$OUT" "usage" "prints usage"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
