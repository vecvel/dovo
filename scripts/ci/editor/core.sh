#!/usr/bin/env bash
# OWNER: CORE-01
# dart-core CI jobs (ARCH §22): test the pure-Dart core of dovo_video (test/core), check the shared
# frame-grid vectors, and run the benchmark gate (CORE-35). The package's analysis runs in
# flutter_packages.sh.
#
# Usage: scripts/ci/editor/core.sh [all|test|benchmark]   (default: all)
#   test       frame vectors, flutter test test/core       (CI job dart-core, macos-26: JSON goldens)
#   benchmark  dart run tool/core/benchmark/run.dart --check (CI job dart-core-benchmark, ubuntu-latest;
#              host-normalized against the dev-Mac baseline, see the package README)
set -euo pipefail
MODE="${1:-all}"
case "$MODE" in all|test|benchmark) ;; *) echo "usage: $0 [all|test|benchmark]" >&2; exit 2 ;; esac
cd "$(dirname "$0")/../../../packages/dovo_video"
flutter pub get
if [ "$MODE" != benchmark ]; then
  dart run tool/core/gen_frame_vectors.dart --check
  flutter test test/core
fi
if [ "$MODE" != test ]; then
  # The JSON report is printed so a baseline refresh can be taken from the CI log of the gate host.
  report="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/dovo_core_benchmark.json"
  status=0
  dart run tool/core/benchmark/run.dart --check --json "$report" || status=$?
  if [ -n "${GITHUB_ACTIONS:-}" ] && [ -f "$report" ]; then
    echo "::group::benchmark report (tool/core/benchmark/baseline.json format)"
    cat "$report"
    echo "::endgroup::"
  fi
  exit "$status"
fi
