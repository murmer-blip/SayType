#!/usr/bin/env bash
# Prints "<12-char sha> <true|false>" for the checkout at $1, or nothing when it is not one.
set -euo pipefail

ROOT="$1"
# A source archive unpacked inside another repository must not report that repository's revision.
[[ -e "$ROOT/.git" ]] || exit 0
command -v git >/dev/null 2>&1 || exit 0
# Git hooks export GIT_DIR and friends, which would override the checkout at $ROOT.
unset $(git rev-parse --local-env-vars 2>/dev/null)
# Git skips an invalid .git and walks up to a parent repository, so require $ROOT to be the top level.
PARENT_PATH="$(git -C "$ROOT" rev-parse --show-cdup 2>/dev/null)" || exit 0
[[ -z "$PARENT_PATH" ]] || exit 0
SHA="$(git -C "$ROOT" rev-parse --verify --short=12 HEAD 2>/dev/null)" || exit 0
# SwiftPM compiles untracked sources, so count them even if the user's git config hides them.
CHANGES="$(git --no-optional-locks -C "$ROOT" status --porcelain --untracked-files=normal 2>/dev/null)" || exit 0
if [[ -n "$CHANGES" ]]; then echo "$SHA true"; else echo "$SHA false"; fi
