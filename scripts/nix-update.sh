#!/usr/bin/env bash
#
# nix-update.sh — bring a running container's Nix and devenv to the pins in
# base/Dockerfile, then delete what they replaced.
#
#   scripts/nix-update.sh <Dockerfile>
#
# The image installs Nix and devenv once, at build time, from NIX_VERSION and
# NIXPKGS_REV. Env Bump keeps those pins current, but a container built from an
# older image keeps its old Nix and devenv. This applies the pins in place:
#
#   1. Nix, if the profile's nix isn't NIX_VERSION: fetch that release's store
#      path for this platform (from its fallback-paths.nix, the same source
#      `nix upgrade-nix` uses), then swap the profile's nix element for it.
#      The element is the one whose store path has bin/nix -- found from the
#      profile, not by resolving `nix` on PATH, whose symlinks lead into a
#      different store path (nix's CLI package) that no element lists.
#      The fetch comes first, so a failed download leaves the profile alone;
#      if installing the new nix fails, the old one is put back.
#   2. devenv, if the profile's devenv element wasn't installed from
#      NIXPKGS_REV: reinstall it from that nixpkgs, putting the old one back
#      on failure. A profile with no devenv element is left alone.
#   3. If either moved: drop the profile's old generations and collect garbage,
#      so the replaced Nix and devenv are deleted rather than kept alive by
#      history.
#
# Run by base/env-update.sh, from a fresh clone of this repo. Exits nonzero on
# any failure; env-update only warns.
#
# Overridable via environment:
#   NIX_UPDATE_PROFILE  profile to update (default: nix's default, ~/.nix-profile)
#   NIXPKGS_ARCHIVE     where <rev>.tar.gz is fetched from, as in base/Dockerfile
#                       (default: https://github.com/NixOS/nixpkgs/archive)

set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 <Dockerfile>" >&2; exit 2; }
dockerfile="$1"

fail() { echo "nix-update: $*" >&2; exit 1; }

pin() { sed -nE "s/^ARG $1=(.+)$/\1/p" "$dockerfile" | head -n 1; }
want_nix="$(pin NIX_VERSION)"
rev="$(pin NIXPKGS_REV)"
[ -n "$want_nix" ] && [ -n "$rev" ] || fail "no NIX_VERSION or NIXPKGS_REV in $dockerfile"

command -v jq >/dev/null 2>&1 || fail "jq is required"
nix_bin="$(command -v nix)" || fail "nix not found"

profile=()
[ -n "${NIX_UPDATE_PROFILE:-}" ] && profile=(--profile "$NIX_UPDATE_PROFILE")

profile_json() { "$nix_bin" profile list --json "${profile[@]}"; }

changed=0

# --- 1. Nix -------------------------------------------------------------------
# "<element><TAB><store path>" for the element that provides bin/nix.
name="" old=""
while IFS=$'\t' read -r n p; do
    if [ -x "$p/bin/nix" ]; then name="$n" old="$p"; break; fi
done < <(profile_json | jq -r '.elements | to_entries[] | .key as $k | .value.storePaths[] | "\($k)\t\(.)"')

if [ -z "$name" ]; then
    echo "nix-update: nix is not in the profile, skipping it"
elif have_nix="$("$old/bin/nix" --version | awk '{ print $NF }')" && [ "$have_nix" = "$want_nix" ]; then
    nix_bin="$old/bin/nix"
    echo "nix-update: nix $have_nix is current"
else
    echo "nix-update: nix $have_nix -> $want_nix"
    case "$(uname -m)" in
        x86_64) system=x86_64-linux ;;
        aarch64 | arm64) system=aarch64-linux ;;
        *) fail "unsupported architecture $(uname -m)" ;;
    esac
    new="$(curl -fsSL "https://releases.nixos.org/nix/nix-$want_nix/fallback-paths.nix" |
        sed -nE "s|^[[:space:]]*$system = \"(/[^\"]+)\";.*|\1|p")"
    [ -n "$new" ] || fail "no $system store path for nix $want_nix"

    nix_bin="$old/bin/nix"
    "$nix_bin" build --no-link "$new" || fail "fetching $new failed"
    "$nix_bin" profile remove "${profile[@]}" "$name"
    if ! "$new/bin/nix" profile add "${profile[@]}" "$new"; then
        "$old/bin/nix" profile add "${profile[@]}" "$old" ||
            echo "nix-update: restoring $old failed too; reinstall it with: $old/bin/nix profile add $old" >&2
        fail "installing nix $want_nix failed; kept $have_nix"
    fi
    nix_bin="$new/bin/nix"
    changed=1
fi

# --- 2. devenv ----------------------------------------------------------------
url="${NIXPKGS_ARCHIVE:-https://github.com/NixOS/nixpkgs/archive}/$rev.tar.gz"
have_url="$(profile_json | jq -r '.elements.devenv.originalUrl // empty')"
if ! profile_json | jq -e '.elements | has("devenv")' >/dev/null; then
    echo "nix-update: devenv is not in the profile, skipping it"
elif [[ "$have_url" == *"$rev"* ]]; then
    echo "nix-update: devenv is current"
else
    echo "nix-update: devenv ${have_url:-(unknown source)} -> $url"
    "$nix_bin" profile remove "${profile[@]}" devenv
    if ! "$nix_bin" profile add "${profile[@]}" "$url#devenv"; then
        if [ -n "$have_url" ]; then
            "$nix_bin" profile add "${profile[@]}" "$have_url#devenv" ||
                echo "nix-update: restoring devenv from $have_url failed too" >&2
        fi
        fail "installing devenv from $url failed"
    fi
    changed=1
fi

# --- 3. delete what was replaced ----------------------------------------------
if [ "$changed" -eq 1 ]; then
    echo "nix-update: deleting old generations and unused store paths"
    "$nix_bin" profile wipe-history "${profile[@]}"
    "$nix_bin" store gc
fi
