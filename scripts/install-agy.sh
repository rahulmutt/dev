#!/usr/bin/env bash
#
# install-agy.sh — install Google Antigravity's CLI (`agy`) at a pinned build.
#
# Antigravity ships no npm package and no GitHub release binaries, so mise
# can't pin it. Google publishes one tarball per build instead, keyed by the
# version and an opaque build id (the same URLs Homebrew's antigravity-cli
# cask uses), holding a single binary named `antigravity`. This installs it as
# ~/.local/bin/agy -- the name and place Google's own install.sh uses -- and
# records the build it installed, so a re-run at the same pin does nothing.
#
# The binary is swapped in with a rename, so an agy that is running keeps
# working. Its self-updater should be off (AGY_CLI_DISABLE_AUTO_UPDATE=true,
# set in base/Dockerfile): the pin, bumped by Env Bump, decides the version.
#
# Usage:
#   scripts/install-agy.sh <version>-<build id>   # e.g. 1.5.29-4984632496750592
#   scripts/install-agy.sh --from <Dockerfile>     # the Dockerfile's AGY_VERSION
#
# Overridable via environment (for tests):
#   AGY_INSTALL_DIR    where agy goes     (default: ~/.local/bin)
#   AGY_STATE_DIR      where the installed build is recorded (default: ~/.local/share/agy)
#   AGY_DOWNLOAD_BASE  tarball base URL   (default: Google's antigravity-public bucket)

set -euo pipefail

fail() { echo "install-agy: $*" >&2; exit 1; }

case "${1:-}" in
    --from)
        [ "$#" -eq 2 ] || fail "usage: $0 --from <Dockerfile>"
        want="$(sed -nE 's/^ARG AGY_VERSION=(.+)$/\1/p' "$2" | head -n 1)"
        [ -n "$want" ] || fail "no AGY_VERSION in $2"
        ;;
    "" | -*) fail "usage: $0 <version>-<build id> | --from <Dockerfile>" ;;
    *) want="$1" ;;
esac
[[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] || fail "$want is not <version>-<build id>"

bin_dir="${AGY_INSTALL_DIR:-$HOME/.local/bin}"
state_dir="${AGY_STATE_DIR:-$HOME/.local/share/agy}"
stamp="$state_dir/version"

if [ -x "$bin_dir/agy" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$want" ]; then
    echo "install-agy: agy $want is current"
    exit 0
fi

case "$(uname -m)" in
    x86_64) platform=linux-x64 file=cli_linux_x64 ;;
    aarch64 | arm64) platform=linux-arm file=cli_linux_arm64 ;;
    *) fail "unsupported architecture $(uname -m)" ;;
esac
url="${AGY_DOWNLOAD_BASE:-https://storage.googleapis.com/antigravity-public/antigravity-cli}/$want/$platform/$file.tar.gz"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

echo "install-agy: installing agy $want"
curl -fsSL "$url" | tar -xz -C "$tmp" || fail "downloading $url failed"
[ -f "$tmp/antigravity" ] || fail "$url has no antigravity binary"

mkdir -p "$bin_dir" "$state_dir"
install -m 0755 "$tmp/antigravity" "$bin_dir/.agy.new"
mv -f "$bin_dir/.agy.new" "$bin_dir/agy"
printf '%s\n' "$want" >"$stamp"
