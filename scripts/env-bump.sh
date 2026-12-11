#!/usr/bin/env bash
#
# Bump the environment: the pinned container toolchain in .config/mise/config.toml,
# the base image pins in base/Dockerfile, and Codex hook trust in
# .codex/config.toml, and render a markdown summary.
#
# Usage:
#   scripts/env-bump.sh [--summary-out <file>]           # bump, then write the summary
#   scripts/env-bump.sh --summary <before> <after>       # render a summary only
#   scripts/env-bump.sh --partial-bump <mise-stderr>     # was the bump partial?
#   scripts/env-bump.sh --rewrite-hooks <config> <block>  # replace codex hook trust tables
#   scripts/env-bump.sh --hooks-summary <before> <after>  # render the hook trust changes
#   scripts/env-bump.sh --rewrite-dockerfile <dockerfile> <pins>  # set base image ARG pins
#   scripts/env-bump.sh --base-summary <before> <after>   # render the base image pin changes
#
# The --summary and --partial-bump forms are pure functions -- over two config
# files, and over a captured stderr log, respectively -- that run no mise and
# touch no network, which is what scripts/tests/env-bump.test.sh drives.
#
# Run daily by .github/workflows/env-bump.yaml.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

# The container toolchain. NOT the repo's root mise.toml, which pins the dev
# tooling (shellcheck) and is deliberately left alone.
CONFIG=".config/mise/config.toml"

# Load ONLY the container-toolchain config. Without this, mise also picks up the
# repo's root mise.toml and would bump the dev tooling (shellcheck) into the same
# PR. This is the same lever check.yaml pulls, pointed the other way.
export MISE_OVERRIDE_CONFIG_FILENAMES="$CONFIG"

# Codex config whose [hooks.state] tables pin the trusted hash of each plugin
# hook. Only those tables are rewritten; the rest of the file is left alone.
CODEX_CONFIG=".codex/config.toml"

# The base image. Its `ARG` pins below are bumped to their latest releases;
# the Debian base is a floating tag (trixie-slim) and needs no bump.
DOCKERFILE="base/Dockerfile"
BASE_PINS=(MISE_VERSION NIX_VERSION NIXPKGS_REV AGY_VERSION)

# Where agy's self-updater looks for the latest build: one JSON manifest per
# platform, whose "url" is the build's tarball (.../antigravity-cli/<version>-<build id>/...).
AGY_MANIFEST_BASE="${AGY_MANIFEST_BASE:-https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests}"

# --bump keeps each entry's existing precision, and every entry is already an
# exact three-part version, so bumped entries stay exactly pinned. `mise upgrade`
# has no --pin flag (that belongs to `mise use`); MISE_PIN makes the exactness a
# guarantee rather than a coincidence.
export MISE_PIN=1

# Tools that other pins declare as an install dependency. Bumped in their own
# pass, before everything else -- see bump() for why.
DEPENDENCY_TOOLS=(node)

TAB="$(printf '\t')"

# Emit "<tool><TAB><version>" for every pin in the [tools] table.
#
# Scoped to that table on purpose: a quoted value anywhere else in the file
# (say, under [settings]) is a setting, not a tool, and must not show up in the
# PR body as though a tool had moved.
#
# Assumes every entry is a plain quoted string ('name = "1.2.3"'). mise also
# accepts an inline-table form ('node = { version = "26.5.0" }'), which this
# regex does not match -- such an entry would silently vanish from the PR
# table instead of appearing as a row. All 26 current pins are plain strings,
# so this is not a live bug, just a limit worth knowing about if mise ever
# rewrites one of them with options.
pins() {
    awk '/^\[tools\]/ { in_tools = 1; next } /^\[/ { in_tools = 0 } in_tools' "$1" |
        sed -nE 's/^[[:space:]]*"?([^"=[:space:]]+)"?[[:space:]]*=[[:space:]]*"([^"]+)".*$/\1\t\2/p'
}

# True if mise's captured stderr shows a tool failed to resolve during a
# bump. `mise upgrade --bump` does not turn that into a nonzero exit -- it
# warns on stderr, drops the tool from the plan, and happily bumps the rest
# (verified empirically). Pure over the given file -- invokes no mise -- so
# it is unit-testable offline via `--partial-bump <file>`
# (scripts/tests/env-bump.test.sh).
tool_resolution_failed() {
    grep -qF 'Failed to resolve tool version list' "$1"
}

# Markdown table of every pin whose version differs between two configs.
# `join` needs both sides sorted on the join field, hence the sort.
render_summary() {
    local before="$1" after="$2" rows
    rows="$(join -t"$TAB" -j 1 \
        <(pins "$before" | sort -t"$TAB" -k1,1) \
        <(pins "$after" | sort -t"$TAB" -k1,1) |
        awk -F'\t' '$2 != $3 { printf "| `%s` | `%s` | `%s` |\n", $1, $2, $3 }')" || return 1

    if [ -z "$rows" ]; then
        echo "No tool updates available."
        return 0
    fi

    echo "\`mise upgrade --bump --minimum-release-age 0s\` found newer releases for the pinned toolchain in \`$CONFIG\`."
    echo
    echo "| Tool | From | To |"
    echo "| --- | --- | --- |"
    echo "$rows"
}

# Print <config> with every [hooks.state."…"] table removed and trailing blank
# lines trimmed, then -- if <block> is non-empty -- a blank line and <block>.
# Pure over the two files.
rewrite_hooks() {
    awk '
        /^\[hooks\.state\./ { skip = 1; next }
        /^\[/ { skip = 0 }
        skip { next }
        { lines[++n] = $0 }
        END {
            while (n > 0 && lines[n] == "") n--
            for (i = 1; i <= n; i++) print lines[i]
        }
    ' "$1"
    if [ -s "$2" ]; then
        echo
        cat "$2"
    fi
}

# Emit "<hook key><TAB><trusted hash>" for every [hooks.state] table, the
# hash being trusted_hash and, if set, "/" and trusted_content_hash -- so a
# change to either shows as a change.
hook_pins() {
    awk '
        function flush() {
            if (key != "" && hash != "") print key "\t" hash (content != "" ? "/" content : "")
            key = ""; hash = ""; content = ""
        }
        function value(line) { sub(/^[^"]*"/, "", line); sub(/".*$/, "", line); return line }
        /^\[hooks\.state\."/ {
            flush()
            key = $0
            sub(/^\[hooks\.state\."/, "", key)
            sub(/"\][[:space:]]*$/, "", key)
            next
        }
        /^\[/ { flush() }
        key != "" && /^trusted_hash[[:space:]]*=/ { hash = value($0) }
        key != "" && /^trusted_content_hash[[:space:]]*=/ { content = value($0) }
        END { flush() }
    ' "$1"
}

# Markdown list of hooks added, changed or removed between two configs, or
# nothing when the trusted set is unchanged. Each side is tagged in the stream
# ("before"/"after") rather than told apart by file identity, so an empty
# before-config needs no special case and no /dev/fd path is involved.
render_hooks_summary() {
    local rows
    rows="$({
        hook_pins "$1" | awk -F'\t' '{ print "before\t" $0 }'
        hook_pins "$2" | awk -F'\t' '{ print "after\t" $0 }'
    } | awk -F'\t' '
        $1 == "before" { before[$2] = $3; next }
        { after[$2] = $3 }
        END {
            for (k in after) {
                if (!(k in before)) print "added\t" k
                else if (before[k] != after[k]) print "changed\t" k
            }
            for (k in before) if (!(k in after)) print "removed\t" k
        }
    ' |
        sort -t"$TAB" -k2,2 |
        awk -F'\t' '{ printf "- %s `%s`\n", $1, $2 }')" || return 1

    [ -n "$rows" ] || return 0

    echo "### Codex hook trust"
    echo
    echo "Re-trusted with \`scripts/codex-hook-hashes.sh\` after installing the plugins declared in \`$CODEX_CONFIG\`:"
    echo
    echo "$rows"
}

# Print <dockerfile> with each `ARG <NAME>=<value>` whose NAME appears in
# <pins> (lines of "<NAME><TAB><value>") set to the pinned value. The comment
# line directly above `ARG NIXPKGS_REV=` becomes "# <NIXPKGS_NOTE>" -- but only
# when the revision actually moves, so a day with no new nixpkgs leaves the
# file byte-identical instead of churning the note's date. Names in <pins>
# with no matching ARG are ignored. Pure over the two files.
rewrite_dockerfile() {
    awk -F'\t' '
        NR == FNR { pin[$1] = $2; next }
        { line[++n] = $0 }
        END {
            for (i = 1; i <= n; i++) {
                if (match(line[i], /^ARG [A-Z_]+=/)) {
                    name = substr(line[i], 5, RLENGTH - 5)
                    old = substr(line[i], RLENGTH + 1)
                    if (name in pin && pin[name] != old) {
                        line[i] = "ARG " name "=" pin[name]
                        if (name == "NIXPKGS_REV" && ("NIXPKGS_NOTE" in pin) && i > 1 && line[i - 1] ~ /^# /)
                            line[i - 1] = "# " pin["NIXPKGS_NOTE"]
                    }
                }
            }
            for (i = 1; i <= n; i++) print line[i]
        }
    ' "$2" "$1"
}

# Markdown table of the $BASE_PINS that differ between two Dockerfiles, or
# nothing when none moved. Pure over the two files.
render_base_summary() {
    local rows
    rows="$({
        awk '/^ARG [A-Z_]+=/ { sub(/^ARG /, ""); i = index($0, "="); print "before\t" substr($0, 1, i - 1) "\t" substr($0, i + 1) }' "$1"
        awk '/^ARG [A-Z_]+=/ { sub(/^ARG /, ""); i = index($0, "="); print "after\t" substr($0, 1, i - 1) "\t" substr($0, i + 1) }' "$2"
    } | awk -F'\t' -v tracked="${BASE_PINS[*]}" '
        BEGIN { n = split(tracked, t, " "); for (i = 1; i <= n; i++) want[t[i]] = i }
        !($2 in want) { next }
        $1 == "before" { before[$2] = $3; next }
        { after[$2] = $3 }
        END {
            for (i = 1; i <= n; i++) {
                k = t[i]
                if ((k in before) && (k in after) && before[k] != after[k])
                    printf "| `%s` | `%s` | `%s` |\n", k, before[k], after[k]
            }
        }
    ')" || return 1

    [ -n "$rows" ] || return 0

    echo "### Base image"
    echo
    echo "Newer releases for the pins in \`$DOCKERFILE\`:"
    echo
    echo "| Pin | From | To |"
    echo "| --- | --- | --- |"
    echo "$rows"
}

# Newest tag of the git repo <url> that matches the extended regex <pattern>,
# in version order. Plain git over HTTPS: no API token, no rate limit.
latest_tag() {
    git ls-remote --tags --refs "$1" |
        sed 's#.*refs/tags/##' |
        grep -E "$2" |
        sort -V |
        tail -n 1
}

# The agy build the manifests at $AGY_MANIFEST_BASE name as latest, as
# <version>-<build id>. Fails unless every platform the image is built for
# names the same build: a pin only one architecture can install would break
# the other's image.
latest_agy() {
    local a url build="" b
    for a in amd64 arm64; do
        url="$(curl -fsSL "$AGY_MANIFEST_BASE/linux_$a.json" | jq -r '.url // empty')" || {
            echo "env-bump: fetching the agy linux_$a manifest failed" >&2
            return 1
        }
        b="$(sed -nE 's#.*/antigravity-cli/([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)/.*#\1#p' <<<"$url")"
        [ -n "$b" ] || { echo "env-bump: no agy build in the linux_$a manifest url '$url'" >&2; return 1; }
        if [ -n "$build" ] && [ "$b" != "$build" ]; then
            echo "env-bump: agy manifests disagree: $build vs $b" >&2
            return 1
        fi
        build="$b"
    done
    echo "$build"
}

# Write the latest base-image pins to <pins>, as rewrite_dockerfile reads them.
# Fails, writing nothing usable, if any lookup fails: a pin that silently fell
# back to "unchanged" would read as "no update" in the PR.
latest_base_pins() {
    local out="$1" mise nix nix_candidates v branch branch_sha ref channel release devenv note agy

    mise="$(latest_tag https://github.com/jdx/mise '^v[0-9]{4}\.[0-9]+\.[0-9]+$')"
    [ -n "$mise" ] || { echo "env-bump: no mise release tag found" >&2; return 1; }

    # A Nix tag can precede its installer on releases.nixos.org; take the
    # newest that is actually downloadable.
    nix_candidates="$(git ls-remote --tags --refs https://github.com/NixOS/nix |
        sed 's#.*refs/tags/##' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -rV | head -n 5)"
    nix=""
    for v in $nix_candidates; do
        if curl -fsSIL -o /dev/null "https://releases.nixos.org/nix/nix-$v/install"; then
            nix="$v"
            break
        fi
    done
    [ -n "$nix" ] || { echo "env-bump: no installable Nix release found" >&2; return 1; }

    # The newest nixos-YY.MM branch whose channel has been released. A channel
    # in beta redirects to ".../nixos-YY.MMbetaNNN...", a released one to
    # ".../nixos-YY.MM.NNNN.<rev>"; beta is skipped.
    branch=""
    while read -r branch_sha ref; do
        branch="${ref#refs/heads/}"
        channel="$(curl -fsS -o /dev/null -w '%{redirect_url}' "https://channels.nixos.org/$branch")" || continue
        release="${channel##*/}"
        if [[ "$release" =~ ^${branch//./\\.}\.[0-9]+\.[0-9a-f]+$ ]]; then
            # The channel URL carries the short rev of the tested commit; the
            # branch head must be that commit, or the channel moved mid-lookup.
            if [[ "$branch_sha" != "${release##*.}"* ]]; then
                echo "env-bump: $branch head $branch_sha is not channel $release" >&2
                return 1
            fi
            break
        fi
        branch=""
    done < <(git ls-remote --heads https://github.com/NixOS/nixpkgs 'refs/heads/nixos-*' |
        awk '$2 ~ /^refs\/heads\/nixos-[0-9][0-9]\.[0-9][0-9]$/' |
        sort -t- -k2 -rV)
    [ -n "$branch" ] || { echo "env-bump: no released nixos channel found" >&2; return 1; }

    # The devenv version is informational (it goes in the note), so a failed
    # lookup just leaves it out.
    devenv="$(curl -fsS "https://raw.githubusercontent.com/NixOS/nixpkgs/$branch_sha/pkgs/by-name/de/devenv/package.nix" |
        sed -nE 's/^[[:space:]]*version = "([^"]+)";.*/\1/p' | head -n 1)" || devenv=""
    # "nixos-26.11.1731.4d32be5ef474" -> "26.11.1731": the rev is on the ARG line.
    release="${release#nixos-}"
    release="${release%.*}"
    note="$branch as of $(date -u +%Y-%m-%d) ($release${devenv:+, devenv $devenv})."

    agy="$(latest_agy)" || return 1

    printf '%s\t%s\n' MISE_VERSION "$mise" NIX_VERSION "$nix" NIXPKGS_REV "$branch_sha" NIXPKGS_NOTE "$note" AGY_VERSION "$agy" >"$out"
}

usage() {
    echo "usage: $0 [--summary-out <file>] | --summary <before> <after> | --partial-bump <stderr-file> | --rewrite-hooks <config> <block> | --hooks-summary <before> <after> | --rewrite-dockerfile <dockerfile> <pins> | --base-summary <before> <after> | --latest-agy" >&2
    exit 2
}

# Write the current [hooks.state] block for the plugins in $CODEX_CONFIG to
# <block>. Installs the plugins into a scratch CODEX_HOME, so neither the
# runner's codex state nor this repo's config is touched. codex comes from
# the toolchain pins: the workflow runs mise-action with install: false, so it
# is only present if the mise bump just moved it -- hence the explicit install.
# Run from the scratch home so codex doesn't also load this repo's
# .codex/config.toml as project config.
refresh_codex_hooks() {
    local block="$1" codex_home codex_bin status=0

    codex_home="$(mktemp -d)"
    cp "$CODEX_CONFIG" "$codex_home/config.toml"

    if mise install codex && codex_bin="$(mise which codex)"; then
        (
            cd "$codex_home"
            export CODEX_HOME="$codex_home"
            PATH="$(dirname "$codex_bin"):$PATH"
            bash "$SCRIPT_DIR/install-codex-plugins.sh" >&2 &&
                bash "$SCRIPT_DIR/codex-hook-hashes.sh" >"$block"
        ) || status=$?
    else
        status=1
    fi

    rm -rf "$codex_home"
    return "$status"
}

# Bump every pin in $CONFIG to the latest available release.
#
# --minimum-release-age 0s takes releases the moment they land, rather than
# waiting out any configured quarantine: this repo's safety net is the devpod
# matrix that runs on the resulting PR, not a waiting period.
#
# The bump runs in two passes, dependencies first. The npm: tools declare
# node as an install dependency, and mise resolves that dependency against
# the config as it stands when the plan is built. In a single pass on a day
# node moves, the plan installs the NEW node but the npm: tools still ask for
# the OLD node -- which was never installed on a fresh runner (mise-action runs
# with install: false) -- and since mise 2026.9.1 that is a hard error rather
# than a fall-through to PATH. Bumping node alone first rewrites its pin and
# installs the new version, so the second pass sees a dependency that is both
# current and present.
bump() {
    local summary_out="$1" before codex_before docker_before stderr_log block rewritten base_pins summary hooks base

    cd "$REPO_ROOT"

    before="$(mktemp)"
    codex_before="$(mktemp)"
    stderr_log="$(mktemp)"
    block="$(mktemp)"
    rewritten="$(mktemp)"
    docker_before="$(mktemp)"
    base_pins="$(mktemp)"
    # shellcheck disable=SC2064  # expand now: the vars are gone by trap time otherwise
    trap "rm -f '$before' '$codex_before' '$docker_before' '$base_pins' '$stderr_log' '$block' '$rewritten'" EXIT
    cp "$CONFIG" "$before"
    cp "$CODEX_CONFIG" "$codex_before"
    cp "$DOCKERFILE" "$docker_before"

    # A failed run must leave no changes behind, in any file.
    restore() {
        cp "$before" "$CONFIG"
        cp "$codex_before" "$CODEX_CONFIG"
        cp "$docker_before" "$DOCKERFILE"
    }

    # A fresh CI runner has never trusted this config, and mise treats an
    # untrusted config as a hard error, not a silent skip.
    mise trust --yes "$CONFIG"

    # Capture mise's stderr to a file so tool_resolution_failed can inspect it
    # afterward, but also copy it to this job's own stderr (after the run
    # completes, so the copy is not racing mise's writes) so an operator
    # watching the Actions log still sees everything mise printed. Both passes
    # append to the same log so the partial-bump check covers the whole bump.
    : >"$stderr_log"
    if ! mise upgrade --bump --yes --minimum-release-age 0s "${DEPENDENCY_TOOLS[@]}" 2>>"$stderr_log" ||
        ! mise upgrade --bump --yes --minimum-release-age 0s 2>>"$stderr_log"; then
        cat "$stderr_log" >&2
        echo "env-bump: mise upgrade exited nonzero" >&2
        restore
        exit 1
    fi
    cat "$stderr_log" >&2

    # A partial bump (one tool failed to resolve, the rest silently moved on)
    # must fail loudly rather than open a PR that looks like a clean bump.
    # No summary is written below, so no PR is opened; this is meant to be a
    # noisy daily failure until a human removes or fixes the dead tool.
    if tool_resolution_failed "$stderr_log"; then
        echo "env-bump: mise failed to resolve one or more pinned tools (see stderr above)." >&2
        echo "env-bump: refusing to open a PR for a partial bump." >&2
        restore
        exit 1
    fi

    # Re-trust the codex plugin hooks. Runs every day, not only when codex
    # moved: plugins are installed from their marketplaces' default branches,
    # so a hook can change upstream with no pin moving. Without the plugins
    # installed there is no way to compute correct hashes, and stale ones
    # would mislead, so a failure here also refuses the PR.
    if ! refresh_codex_hooks "$block"; then
        echo "env-bump: refreshing codex hook trust failed (see above)." >&2
        restore
        exit 1
    fi
    # Build everything in temp files and command substitutions first, and
    # touch $CODEX_CONFIG only once the rewrite has succeeded. Any failure from
    # here on restores both files and refuses the PR.
    if ! rewrite_hooks "$codex_before" "$block" >"$rewritten"; then
        echo "env-bump: rewriting codex hook trust failed." >&2
        restore
        exit 1
    fi
    # cp, not mv: keep the file's mode rather than mktemp's 0600.
    cp "$rewritten" "$CODEX_CONFIG" || { restore; exit 1; }

    # Bump the base image pins. These aren't mise tools, so they're looked up
    # directly; a failed lookup refuses the PR like any other partial bump.
    if ! latest_base_pins "$base_pins" ||
        ! rewrite_dockerfile "$docker_before" "$base_pins" >"$rewritten"; then
        echo "env-bump: bumping the base image pins in $DOCKERFILE failed (see above)." >&2
        restore
        exit 1
    fi
    cp "$rewritten" "$DOCKERFILE" || { restore; exit 1; }

    if ! summary="$(render_summary "$before" "$CONFIG")" ||
        ! hooks="$(render_hooks_summary "$codex_before" "$CODEX_CONFIG")" ||
        ! base="$(render_base_summary "$docker_before" "$DOCKERFILE")"; then
        echo "env-bump: rendering the summary failed." >&2
        restore
        exit 1
    fi
    if [ -n "$base" ]; then
        summary="$summary"$'\n\n'"$base"
    fi
    if [ -n "$hooks" ]; then
        summary="$summary"$'\n\n'"$hooks"
    fi
    printf '%s\n' "$summary"
    if [ -n "$summary_out" ]; then
        printf '%s\n' "$summary" > "$summary_out"
    fi
}

main() {
    local summary_out=""

    case "${1:-}" in
        --summary)
            [ "$#" -eq 3 ] || usage
            render_summary "$2" "$3"
            return 0
            ;;
        --partial-bump)
            [ "$#" -eq 2 ] || usage
            if tool_resolution_failed "$2"; then
                return 0
            else
                return 1
            fi
            ;;
        --rewrite-hooks)
            [ "$#" -eq 3 ] || usage
            rewrite_hooks "$2" "$3"
            return 0
            ;;
        --hooks-summary)
            [ "$#" -eq 3 ] || usage
            render_hooks_summary "$2" "$3"
            return 0
            ;;
        --rewrite-dockerfile)
            [ "$#" -eq 3 ] || usage
            rewrite_dockerfile "$2" "$3"
            return 0
            ;;
        --base-summary)
            [ "$#" -eq 3 ] || usage
            render_base_summary "$2" "$3"
            return 0
            ;;
        --latest-agy)
            [ "$#" -eq 1 ] || usage
            latest_agy
            return
            ;;
    esac

    while [ "$#" -gt 0 ]; do
        case "$1" in
            --summary-out)
                [ "$#" -ge 2 ] || usage
                summary_out="$2"
                shift 2
                ;;
            *)
                usage
                ;;
        esac
    done

    bump "$summary_out"
}

main "$@"
