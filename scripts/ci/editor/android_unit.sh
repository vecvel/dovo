#!/usr/bin/env bash
# OWNER: ENG-09
#
# android-unit CI job (ARCH §22, BUILD_PLAN ENG-09):
#
#   1. `flutter build apk` of the editor engine example host (release by default; the example
#      signs release builds with the debug key);
#   2. the JVM unit tests of the media engine's render layer and of the plugin through the
#      example's Gradle build: ./gradlew :dovo_media_engine:testDebugUnitTest
#      :dovo_render:testDebugUnitTest. The example's dovo_test_harness.gradle
#      adds the ENG-05 barcode reader source root and passes the shared fixture roots
#      (dovo.fixtures*, see JvmFixtures.kt).
#
# Usage:
#   scripts/ci/editor/android_unit.sh
#
# Environment:
#   DOVO_ANDROID_APK_MODE  release (default), debug, or none to skip the APK build
#   DOVO_GRADLE_ARGS       extra Gradle arguments (CI adds --no-daemon)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
EXAMPLE="$ROOT/packages/dovo_render/example"
MODE="${DOVO_ANDROID_APK_MODE:-release}"

GHA="${GITHUB_ACTIONS:-}"
group() { if [ "$GHA" = true ]; then echo "::group::$1"; else echo "==> $1"; fi; }
endgroup() { if [ "$GHA" = true ]; then echo "::endgroup::"; fi; }
die() { if [ "$GHA" = true ]; then echo "::error title=android-unit::$1"; else echo "error: $1" >&2; fi; exit 1; }

case "${1:-}" in
  -h | --help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "unknown argument $1" >&2; exit 2 ;;
esac

command -v flutter >/dev/null || die "flutter not found: install Flutter 3.44.2"
command -v java >/dev/null || die "java not found: install JDK 17 (Temurin)"

declare -a GRADLE_ARGS=()
if [ "$GHA" = true ]; then GRADLE_ARGS+=(--no-daemon); fi
for a in ${DOVO_GRADLE_ARGS:-}; do GRADLE_ARGS+=("$a"); done

group "flutter pub get (example)"
(cd "$EXAMPLE" && flutter pub get)
endgroup

case "$MODE" in
  release | debug)
    group "flutter build apk --$MODE (example)"
    (cd "$EXAMPLE" && flutter build apk "--$MODE")
    endgroup
    ;;
  none)
    group "flutter build apk --config-only (example)"
    (cd "$EXAMPLE" && flutter build apk --debug --config-only)
    endgroup
    ;;
  *) die "DOVO_ANDROID_APK_MODE must be release, debug or none (got '$MODE')" ;;
esac

[ -x "$EXAMPLE/android/gradlew" ] || die "example/android/gradlew missing after the Flutter build"

group "engine and plugin JVM unit tests (:dovo_media_engine:testDebugUnitTest :dovo_render:testDebugUnitTest)"
(cd "$EXAMPLE/android" && ./gradlew "${GRADLE_ARGS[@]+"${GRADLE_ARGS[@]}"}" :dovo_media_engine:testDebugUnitTest :dovo_render:testDebugUnitTest)
endgroup

echo "android-unit: OK"
