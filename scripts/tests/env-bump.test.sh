#!/usr/bin/env bash
#
# Tests for scripts/env-bump.sh.
#
# The renderer is a pure function over two mise configs -- given the config
# before and after a bump, it produces the markdown table that becomes the PR
# body. That purity is the point: these tests never invoke mise and never touch
# the network, so `mise run test` stays fast and offline.
#
# Run directly, or via `mise run test`.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
BUMP="$REPO_ROOT/scripts/env-bump.sh"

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

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A config shaped like the real .config/mise/config.toml: a [settings] table
# ahead of [tools], a plain tool, and the two quoted-key backends (npm:, github:).
cat > "$WORK/before.toml" <<'EOF'
[settings.npm]
bun = true

[settings]
decoy = "9.9.9"

[tools]
jq = "1.8.0"
ripgrep = "15.1.0"

"npm:skills" = "1.5.0"
"github:rahulmutt/vsync" = "0.6.0"
EOF

# jq, npm:skills and github:rahulmutt/vsync moved; ripgrep did not.
sed -e 's/^jq = .*/jq = "1.8.2"/' \
    -e 's/^"npm:skills" = .*/"npm:skills" = "1.5.17"/' \
    -e 's|^"github:rahulmutt/vsync" = .*|"github:rahulmutt/vsync" = "0.6.1"|' \
    "$WORK/before.toml" > "$WORK/after.toml"

echo "env-bump tests"

# ===========================================================================
echo
echo "test: a bump renders one table row per changed tool"
OUT="$(bash "$BUMP" --summary "$WORK/before.toml" "$WORK/after.toml")"
assert_contains "$OUT" '| Tool | From | To |' "table header is present"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `jq` | `1.8.0` | `1.8.2` |' "core-backend tool row"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `npm:skills` | `1.5.0` | `1.5.17` |' "npm-backend tool row, key unquoted"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `github:rahulmutt/vsync` | `0.6.0` | `0.6.1` |' "github-backend tool row, key unquoted"
assert_contains "$OUT" 'minimum-release-age 0s' "preamble names the command that produced the bump"

# ===========================================================================
echo
echo "test: unchanged pins and non-[tools] keys stay out of the table"
assert_not_contains "$OUT" 'ripgrep' "an unchanged tool is not listed"
assert_not_contains "$OUT" 'decoy' "a quoted value outside [tools] is not mistaken for a tool"

# ===========================================================================
echo
echo "test: identical configs report no updates and render no table"
OUT="$(bash "$BUMP" --summary "$WORK/before.toml" "$WORK/before.toml")"
assert_contains "$OUT" 'No tool updates available.' "says so plainly"
assert_not_contains "$OUT" '| Tool |' "no empty table is emitted"

# ===========================================================================
echo
echo "test: --partial-bump detects a tool that failed to resolve"
cat > "$WORK/stderr-failed.log" <<'EOF'
mise INFO installing jq 1.8.2
mise WARN Failed to resolve tool version list for npm:skills : some network error
mise INFO installing ripgrep 15.1.0
EOF
if bash "$BUMP" --partial-bump "$WORK/stderr-failed.log"; then
    ok "warning in stderr is detected as a partial bump"
else
    bad "warning in stderr is detected as a partial bump (exited nonzero)"
fi

echo
echo "test: --partial-bump treats clean stderr as a full bump"
cat > "$WORK/stderr-clean.log" <<'EOF'
mise INFO installing jq 1.8.2
mise INFO installing ripgrep 15.1.0
EOF
if bash "$BUMP" --partial-bump "$WORK/stderr-clean.log"; then
    bad "clean stderr is not mistaken for a partial bump (exited zero)"
else
    ok "clean stderr is not mistaken for a partial bump"
fi

echo
echo "test: --partial-bump treats empty stderr as a full bump"
: > "$WORK/stderr-empty.log"
if bash "$BUMP" --partial-bump "$WORK/stderr-empty.log"; then
    bad "empty stderr is not mistaken for a partial bump (exited zero)"
else
    ok "empty stderr is not mistaken for a partial bump"
fi

# ===========================================================================
# Codex hook trust. A config shaped like the real .codex/config.toml: settings,
# a plugin table, then the [hooks.state] tables at the end.
cat > "$WORK/codex-before.toml" <<'EOF'
model = "gpt-5.5"

[plugins."a@m"]
enabled = true

[hooks.state."a@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:aaa"

[hooks.state."b@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:bbb"
EOF

# b changed, a removed, c added.
cat > "$WORK/block.toml" <<'EOF'
[hooks.state."b@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:BBB"

[hooks.state."c@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:ccc"
EOF

echo
echo "test: --rewrite-hooks replaces every hooks table with the block"
OUT="$(bash "$BUMP" --rewrite-hooks "$WORK/codex-before.toml" "$WORK/block.toml")"
EXPECTED='model = "gpt-5.5"

[plugins."a@m"]
enabled = true

[hooks.state."b@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:BBB"

[hooks.state."c@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:ccc"'
if [ "$OUT" = "$EXPECTED" ]; then ok "hooks tables replaced, other tables kept"; else bad "hooks tables replaced, other tables kept (got: $OUT)"; fi
bash "$BUMP" --rewrite-hooks "$WORK/codex-before.toml" "$WORK/block.toml" > "$WORK/rewritten.toml"
if [ "$(tail -c1 "$WORK/rewritten.toml" | od -An -c | tr -d ' ')" = '\n' ]; then ok "output ends with a newline"; else bad "output ends with a newline"; fi

echo
echo "test: --rewrite-hooks keeps a non-hook table that follows the hooks tables"
{ cat "$WORK/codex-before.toml"; printf '\n[plugins."z@m"]\nenabled = true\n'; } > "$WORK/codex-trailing.toml"
OUT="$(bash "$BUMP" --rewrite-hooks "$WORK/codex-trailing.toml" "$WORK/block.toml")"
assert_contains "$OUT" "$(printf '[plugins."z@m"]\nenabled = true')" "trailing plugin table survives"
assert_not_contains "$OUT" 'sha256:aaa' "old hook pins are gone"

echo
echo "test: --rewrite-hooks handles a config with no hooks tables"
OUT="$(bash "$BUMP" --rewrite-hooks "$WORK/before.toml" "$WORK/block.toml")"
EXPECTED="$(cat "$WORK/before.toml")

$(cat "$WORK/block.toml")"
if [ "$OUT" = "$EXPECTED" ]; then ok "block appended after one blank line"; else bad "block appended after one blank line (got: $OUT)"; fi

echo
echo "test: --rewrite-hooks with an empty block drops the hooks tables"
: > "$WORK/empty-block.toml"
OUT="$(bash "$BUMP" --rewrite-hooks "$WORK/codex-before.toml" "$WORK/empty-block.toml")"
assert_not_contains "$OUT" 'hooks.state' "no hooks tables remain"
assert_contains "$OUT" '[plugins."a@m"]' "plugin table kept"

echo
echo "test: --rewrite-hooks round-trips the real config byte for byte"
# The daily run regenerates the same block when nothing changed upstream; any
# byte difference would open a whitespace-only PR every day.
REAL="$REPO_ROOT/.codex/config.toml"
awk '/^\[hooks\.state\./ { on = 1 } on' "$REAL" > "$WORK/real-block.toml"
if bash "$BUMP" --rewrite-hooks "$REAL" "$WORK/real-block.toml" | cmp -s - "$REAL"; then
    ok "unchanged hooks rewrite to an identical file"
else
    bad "unchanged hooks rewrite to an identical file"
fi

echo
echo "test: --hooks-summary lists added, changed and removed hooks"
OUT="$(bash "$BUMP" --hooks-summary "$WORK/codex-before.toml" "$WORK/rewritten.toml")"
assert_contains "$OUT" '### Codex hook trust' "section heading"
# shellcheck disable=SC2016
assert_contains "$OUT" '- removed `a@m:hooks.json:stop:0:0`' "removed hook"
# shellcheck disable=SC2016
assert_contains "$OUT" '- changed `b@m:hooks.json:stop:0:0`' "changed hook"
# shellcheck disable=SC2016
assert_contains "$OUT" '- added `c@m:hooks.json:stop:0:0`' "added hook"

echo
echo "test: --hooks-summary counts a trusted_content_hash change as a change"
cat > "$WORK/content-before.toml" <<'EOF'
[hooks.state."a@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:aaa"
trusted_content_hash = "sha256:c1"

[hooks.state."b@m:hooks.json:stop:0:0"]
trusted_hash = "sha256:bbb"
EOF
sed 's/sha256:c1/sha256:c2/' "$WORK/content-before.toml" > "$WORK/content-after.toml"
OUT="$(bash "$BUMP" --hooks-summary "$WORK/content-before.toml" "$WORK/content-after.toml")"
# shellcheck disable=SC2016
assert_contains "$OUT" '- changed `a@m:hooks.json:stop:0:0`' "content-only change listed"
assert_not_contains "$OUT" 'b@m' "unchanged hook not listed"
OUT="$(bash "$BUMP" --hooks-summary "$WORK/content-before.toml" "$WORK/content-before.toml")"
if [ -z "$OUT" ]; then ok "identical content hashes summarize to nothing"; else bad "identical content hashes summarize to nothing (got: $OUT)"; fi
OUT="$(bash "$BUMP" --rewrite-hooks "$WORK/codex-before.toml" "$WORK/content-after.toml")"
assert_contains "$OUT" 'trusted_content_hash = "sha256:c2"' "--rewrite-hooks keeps trusted_content_hash"

echo
echo "test: --hooks-summary with no hooks before lists every hook as added"
OUT="$(bash "$BUMP" --hooks-summary "$WORK/before.toml" "$WORK/rewritten.toml")"
# shellcheck disable=SC2016
assert_contains "$OUT" '- added `b@m:hooks.json:stop:0:0`' "b added"
# shellcheck disable=SC2016
assert_contains "$OUT" '- added `c@m:hooks.json:stop:0:0`' "c added"

echo
echo "test: --hooks-summary with a zero-byte before file lists every hook as added"
: > "$WORK/empty-before.toml"
OUT="$(bash "$BUMP" --hooks-summary "$WORK/empty-before.toml" "$WORK/rewritten.toml")"
# shellcheck disable=SC2016
assert_contains "$OUT" '- added `b@m:hooks.json:stop:0:0`' "b added from empty file"
# shellcheck disable=SC2016
assert_contains "$OUT" '- added `c@m:hooks.json:stop:0:0`' "c added from empty file"
assert_not_contains "$OUT" 'removed' "nothing removed"

echo
echo "test: --hooks-summary prints nothing when no hook changed"
OUT="$(bash "$BUMP" --hooks-summary "$WORK/codex-before.toml" "$WORK/codex-before.toml")"
if [ -z "$OUT" ]; then ok "empty output"; else bad "empty output (got: $OUT)"; fi

# ===========================================================================
# Base image pins: a Dockerfile shaped like base/Dockerfile, with untracked
# ARGs (with and without a value) around the tracked ones.
cat > "$WORK/Dockerfile" <<'EOF'
FROM debian:trixie-slim
ARG USERNAME=dev
ARG NIX_VERSION=2.35.2
# nixos-26.05 as of 2026-10-02 (devenv 2.1.2).
ARG NIXPKGS_REV=aaaa
ARG MISE_VERSION=v2026.10.0
ARG TARGETARCH
ARG AGY_VERSION=1.5.28-111
EOF
printf '%s\t%s\n' MISE_VERSION v2026.12.6 NIX_VERSION 2.36.0 NIXPKGS_REV bbbb AGY_VERSION 1.5.29-222 \
    NIXPKGS_NOTE 'nixos-26.11 as of 2026-12-10 (26.11.1731, devenv 2.4.0).' > "$WORK/pins.tsv"

echo
echo "test: --rewrite-dockerfile sets each tracked ARG and the nixpkgs note"
OUT="$(bash "$BUMP" --rewrite-dockerfile "$WORK/Dockerfile" "$WORK/pins.tsv")"
printf '%s\n' "$OUT" > "$WORK/Dockerfile.after"
assert_contains "$OUT" 'ARG MISE_VERSION=v2026.12.6' "mise pin"
assert_contains "$OUT" 'ARG NIX_VERSION=2.36.0' "nix pin"
assert_contains "$OUT" 'ARG AGY_VERSION=1.5.29-222' "agy pin"
assert_contains "$OUT" "$(printf '# nixos-26.11 as of 2026-12-10 (26.11.1731, devenv 2.4.0).\nARG NIXPKGS_REV=bbbb')" "nixpkgs pin and its note"
assert_contains "$OUT" 'ARG USERNAME=dev' "untracked ARG kept"
assert_contains "$OUT" 'ARG TARGETARCH' "ARG without a value kept"
assert_contains "$OUT" 'FROM debian:trixie-slim' "base image line kept"
assert_not_contains "$OUT" 'NIXPKGS_NOTE' "the note is not written as an ARG"

echo
echo "test: --rewrite-dockerfile keeps the nixpkgs note when the rev didn't move"
printf '%s\t%s\n' NIXPKGS_REV aaaa NIXPKGS_NOTE 'nixos-26.05 as of 2099-01-01 (26.05.1, devenv 9).' > "$WORK/same.tsv"
OUT="$(bash "$BUMP" --rewrite-dockerfile "$WORK/Dockerfile" "$WORK/same.tsv")"
if [ "$OUT" = "$(cat "$WORK/Dockerfile")" ]; then ok "file unchanged"; else bad "file unchanged (got: $OUT)"; fi

echo
echo "test: --base-summary lists the moved pins"
OUT="$(bash "$BUMP" --base-summary "$WORK/Dockerfile" "$WORK/Dockerfile.after")"
assert_contains "$OUT" '### Base image' "section heading"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `MISE_VERSION` | `v2026.10.0` | `v2026.12.6` |' "mise row"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `NIX_VERSION` | `2.35.2` | `2.36.0` |' "nix row"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `NIXPKGS_REV` | `aaaa` | `bbbb` |' "nixpkgs row"
# shellcheck disable=SC2016
assert_contains "$OUT" '| `AGY_VERSION` | `1.5.28-111` | `1.5.29-222` |' "agy row"
assert_not_contains "$OUT" 'USERNAME' "untracked ARG not listed"

echo
echo "test: --base-summary prints nothing when no pin moved"
OUT="$(bash "$BUMP" --base-summary "$WORK/Dockerfile" "$WORK/Dockerfile")"
if [ -z "$OUT" ]; then ok "empty output"; else bad "empty output (got: $OUT)"; fi

# ===========================================================================
# The latest agy build, from a manifest per platform. Local file:// manifests
# stand in for Google's updater.
manifest() { # <dir> <arch> <url field>
    mkdir -p "$1"
    printf '{"version":"x","url":"%s"}\n' "$3" > "$1/linux_$2.json"
}
TARBALLS=https://storage.googleapis.com/antigravity-public/antigravity-cli
manifest "$WORK/agy-same" amd64 "$TARBALLS/1.5.30-333/linux-x64/cli_linux_x64.tar.gz"
manifest "$WORK/agy-same" arm64 "$TARBALLS/1.5.30-333/linux-arm/cli_linux_arm64.tar.gz"
manifest "$WORK/agy-split" amd64 "$TARBALLS/1.5.30-333/linux-x64/cli_linux_x64.tar.gz"
manifest "$WORK/agy-split" arm64 "$TARBALLS/1.5.29-222/linux-arm/cli_linux_arm64.tar.gz"
manifest "$WORK/agy-odd" amd64 "https://example.invalid/agy-latest.tar.gz"
manifest "$WORK/agy-odd" arm64 "https://example.invalid/agy-latest.tar.gz"
mkdir -p "$WORK/agy-missing"

echo
echo "test: --latest-agy reads the build both manifests name"
if OUT="$(AGY_MANIFEST_BASE="file://$WORK/agy-same" bash "$BUMP" --latest-agy 2>&1)"; then
    if [ "$OUT" = "1.5.30-333" ]; then ok "build 1.5.30-333"; else bad "build 1.5.30-333 (got: $OUT)"; fi
else
    bad "lookup succeeds (got: $OUT)"
fi

for case in split:disagree odd:"no agy build" missing:"manifest failed"; do
    dir="${case%%:*}" why="${case#*:}"
    echo
    echo "test: --latest-agy fails when the manifests are $dir"
    if OUT="$(AGY_MANIFEST_BASE="file://$WORK/agy-$dir" bash "$BUMP" --latest-agy 2>&1)"; then
        bad "lookup fails (got: $OUT)"
    else
        ok "lookup fails"
        assert_contains "$OUT" "$why" "says why"
    fi
done

# ===========================================================================
echo
if [ "$FAIL" -eq 0 ]; then
    printf '\033[32mAll %d checks passed.\033[0m\n' "$PASS"
    exit 0
else
    printf '\033[31m%d passed, %d FAILED.\033[0m\n' "$PASS" "$FAIL"
    exit 1
fi
