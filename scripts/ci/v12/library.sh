#!/usr/bin/env bash
# OWNER: INT-101
# v12-dart CI job (BUILD_PLAN v1.2 INT-101; ARCH v1.2 §12): analyze (--fatal-infos) and test
# dovo_library (the Files & Media Home: library core, native, downloads and search; Dart side,
# native tests run in the ios job and on the Android lane), then the photo, colour and beauty tests
# of dovo_render (VED tickets) and the core's purity and barrel contract. Nothing is downloaded
# beyond pub dependency resolution; no test reaches the network.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
in_ci="${GITHUB_ACTIONS:-false}"

group() { if [ "$in_ci" = "true" ]; then echo "::group::$1"; else echo "== $1"; fi; }
endgroup() { if [ "$in_ci" = "true" ]; then echo "::endgroup::"; fi; }

dir="$repo/packages/dovo_library"
group "dovo_library (flutter)"
# Timing tests (tag `benchmark`) run on their own, one at a time, after the rest, so the parallel
# runner's load doesn't skew them (FIX after the Windows-host re-run 33b3b8d).
(cd "$dir" && flutter pub get && flutter analyze --fatal-infos && flutter test -x benchmark && flutter test -t benchmark -j 1)
endgroup

render="$repo/packages/dovo_render"
group "dovo_render photo, colour and beauty tests"
targets=()
for t in test/photo test/color test/beauty; do
  [ -e "$render/$t" ] && targets+=("$t")
done
(cd "$render" && flutter pub get && flutter analyze --fatal-infos && flutter test "${targets[@]}")
endgroup

core="$repo/packages/dovo_editor_core"
group "dovo_editor_core purity and barrel contract"
targets=(test/purity_test.dart)
for t in test/ops/photo_bridge test/ops/beauty test/eval/easing test/model/beauty test/plan/beauty; do
  [ -e "$core/$t" ] && targets+=("$t")
done
(cd "$core" && dart pub get && dart analyze --fatal-infos && dart test "${targets[@]}")
endgroup
