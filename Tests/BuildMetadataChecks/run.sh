#!/usr/bin/env bash
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/scripts/build-metadata.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Keep the caller's repository and git configuration out of the fixtures.
unset $(git rev-parse --local-env-vars)
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

check() {
  local name="$1" expected="$2" actual status=0
  shift 2
  actual="$("$@" 2>&1)" || status=$?
  if [[ "$status" -ne 0 || "$actual" != "$expected" ]]; then
    echo "BuildMetadataChecks: $name: expected '$expected' (exit 0), got '$actual' (exit $status)" >&2
    exit 1
  fi
}

commit() {
  git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m "$2"
}

REPO="$WORK/repo with space"
git init -q "$REPO"
check "no commits" "" "$SCRIPT" "$REPO"

echo one > "$REPO/tracked"
git -C "$REPO" add tracked
commit "$REPO" first
SHA="$(git -C "$REPO" rev-parse HEAD)"
SHA="${SHA:0:12}"
check "clean" "$SHA false" "$SCRIPT" "$REPO"

echo two > "$REPO/tracked"
check "modified file" "$SHA true" "$SCRIPT" "$REPO"
echo one > "$REPO/tracked"
check "restored file" "$SHA false" "$SCRIPT" "$REPO"

# In a linked worktree .git is a file.
git -C "$REPO" worktree add -q --detach "$WORK/worktree"
check "linked worktree" "$SHA false" "$SCRIPT" "$WORK/worktree"

git init -q "$WORK/other"
commit "$WORK/other" other
check "inherited GIT_DIR" "$SHA false" env GIT_DIR="$WORK/other/.git" "$SCRIPT" "$REPO"

mkdir "$WORK/empty-path"
check "no git in PATH" "" env PATH="$WORK/empty-path" /bin/bash "$SCRIPT" "$REPO"

mkdir "$REPO/nested"
echo source > "$REPO/nested/file"
check "untracked file" "$SHA true" "$SCRIPT" "$REPO"
git -C "$REPO" config status.showUntrackedFiles no
check "untracked file hidden by git config" "$SHA true" "$SCRIPT" "$REPO"

check "directory nested in a repository" "" "$SCRIPT" "$REPO/nested"
mkdir "$REPO/nested/.git"
check "invalid .git nested in a repository" "" "$SCRIPT" "$REPO/nested"

echo "BuildMetadataChecks: all checks passed"
