#!/usr/bin/env bash
#
# install-agy-plugins.sh — install the Antigravity (agy) plugins declared in
# ~/.config/antigravity/plugins.json.
#
# agy keeps no list of the plugins it should have: it only has what
# `agy plugin install` put in ~/.gemini/config/plugins/. So this repo keeps the
# list -- GitHub URLs, which agy installs whether the repo ships an Antigravity
# plugin (.antigravity-plugin/plugin.json) or a Claude Code one -- and this
# installs each entry.
#
# agy has no `plugin update`: installing over an installed plugin is the
# update, swapped in whole and rolled back if it fails. So every run, at build
# time or from env-update, brings every plugin to its latest version.
#
# Usage:
#   scripts/install-agy-plugins.sh
#
# Reads ~/.config/antigravity/plugins.json: {"plugins": ["https://github.com/<owner>/<repo>", ...]}.

set -euo pipefail

[ "$#" -eq 0 ] || { echo "usage: $0" >&2; exit 2; }

list="$HOME/.config/antigravity/plugins.json"

if [ ! -f "$list" ]; then
    echo "install-agy-plugins: no plugin list at $list" >&2
    exit 1
fi

status=0
for src in $(jq -r '.plugins // [] | .[] | strings' "$list"); do
    # Keep going on a failure, so one bad plugin doesn't hold back the rest.
    agy plugin install "$src" </dev/null || {
        echo "install-agy-plugins: installing $src failed" >&2
        status=1
    }
done
exit "$status"
