#!/usr/bin/env bash
# Regenerates the `release` branch from <ref> (default: HEAD) and pushes it.
#
#   scripts/release/publish_snapshot.sh [ref]
#
# `release` only ever holds release trees (see make_release_tree.sh): each run replaces its
# contents with the tree of <ref> and commits the difference, so it never needs merging.
set -euo pipefail

ref="${1:-HEAD}"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(git -C "$here" rev-parse --show-toplevel)"
sha="$(git -C "$root" rev-parse --short "$ref")"
work="$(mktemp -d)"
trap 'git -C "$root" worktree remove --force "$work/release" 2>/dev/null || true; rm -rf "$work"' EXIT

"$here/make_release_tree.sh" "$ref" "$work/tree"

if git -C "$root" fetch -q --depth=1 origin release 2>/dev/null; then
  git -C "$root" worktree add -q -B release "$work/release" FETCH_HEAD
else
  git -C "$root" worktree add -q --detach "$work/release" "$ref"
  git -C "$work/release" checkout -q --orphan release
fi

cd "$work/release"
git rm -rqf --cached . >/dev/null 2>&1 || true
find . -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
cp -a "$work/tree/." .
git add -A
if git diff --cached --quiet; then
  echo "release already matches $sha"
  exit 0
fi
git commit -q -m "Release from main $sha"
git push -q origin HEAD:release
echo "release updated to main $sha ($(git rev-parse --short HEAD))"
