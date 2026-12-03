#!/usr/bin/env bash
# Writes the release tree of <ref> into <out>: the tracked files without the planning docs,
# experiments and assistant notes, with internal notes stripped from source comments.
#
#   scripts/release/make_release_tree.sh <ref> <out>
#
# Only files are removed and comments edited; code is untouched, and the release workflow checks
# that the result still analyzes, tests and builds.
set -euo pipefail

ref="$1"
out="$2"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(git -C "$here" rev-parse --show-toplevel)"

rm -rf "$out"
mkdir -p "$out"
git -C "$root" archive "$ref" | tar -x -C "$out"

# Planning docs, experiments, assistant notes and the internal CI lanes.
remove=(
  AGENTS.md CLAUDE.md GEMINI.md
  docs spikes tool
  publishing/README.md
  .github/workflows/dovo-ci.yml
  .github/workflows/dovo-device.yml
  .github/workflows/release-snapshot.yml
  scripts/release
)
for path in "${remove[@]}"; do
  rm -rf "${out:?}/$path"
done

python3 -I "$here/strip_notes.py" "$out"

cp "$here/README.release.md" "$out/README.md"
cat >> "$out/.gitignore" <<'EOF'

# AI assistants and agents
.claude/
CLAUDE.md
CLAUDE.local.md
AGENTS.md
GEMINI.md
.gemini/
.codex/
.cursor/
.cursorrules
.cursorignore
.windsurf/
.windsurfrules
.aider*
.continue/
.copilot/
.github/copilot-instructions.md
.roo/
.clinerules
.kiro/
.junie/
.mcp.json
.freebuff/
EOF
echo "release tree of $(git -C "$root" rev-parse --short "$ref") written to $out"
