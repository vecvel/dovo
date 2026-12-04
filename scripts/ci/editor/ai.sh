#!/usr/bin/env bash
# OWNER: AIS-01
# ai-dart CI job (AI_STUDIO_PLAN §5.5 AIS-01; ARCH v1.2 §12): analyze (--fatal-infos) and test the
# AI layer, dovo_ai (providers, studio, transcription, speech, faces), and dovo_ai_ui and
# dovo_ai_genkit when they exist. No test may reach a non-loopback host (AI_STUDIO_PLAN §5.1
# rule 4); nothing is downloaded beyond pub dependency resolution.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
in_ci="${GITHUB_ACTIONS:-false}"

group() { if [ "$in_ci" = "true" ]; then echo "::group::$1"; else echo "== $1"; fi; }
endgroup() { if [ "$in_ci" = "true" ]; then echo "::endgroup::"; fi; }

for pkg in dovo_ai dovo_ai_ui dovo_ai_genkit; do
  dir="$repo/packages/$pkg"
  if [ ! -f "$dir/pubspec.yaml" ]; then
    if [ "$pkg" = dovo_ai ]; then
      if [ "$in_ci" = "true" ]; then echo "::error title=ai-dart::packages/dovo_ai is missing"; fi
      echo "ai.sh: packages/dovo_ai is missing" >&2
      exit 1
    fi
    echo "skip $pkg (not created yet)"
    continue
  fi
  group "$pkg"
  (cd "$dir" && flutter pub get && flutter analyze --fatal-infos && flutter test)
  endgroup
done
# The Auto captions eval harness lives with the video editor that owns the captions pipeline.
group "captions eval harness"
(cd "$repo/packages/dovo_editor" && flutter pub get && flutter test tool/captions)
endgroup
