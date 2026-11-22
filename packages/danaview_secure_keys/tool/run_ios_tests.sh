#!/usr/bin/env bash
# OWNER: AIS-11
#
# Native iOS checks of danaview_secure_keys (AIS-11 acceptance), on an already booted simulator:
#
#   1. RunnerTests (XCTest) of the example host: the Keychain store round trip, accessibility
#      WhenUnlockedThisDeviceOnly, not synchronizable, the last4 rule, the host API's codes;
#   2. check_ios_min_os.sh (D-41) on the built danaview_secure_keys.framework (and, with
#      --device, on a release device build of the example app);
#   3. with --integration, the example's integration_test round trip (Dart -> Pigeon -> Keychain).
#
# Usage: packages/danaview_secure_keys/tool/run_ios_tests.sh <booted-simulator-udid> [--device] [--integration]
# The tests write only to the Keychain service com.vecvel.danaview.ai.tests and to example.*
# accounts, and remove them. Output never contains a key.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pkg="$(cd "$here/.." && pwd)"
root="$(cd "$pkg/../.." && pwd)"
example="$pkg/example"
udid="${1:-}"
shift || true
device=false
integration=false
for arg in "$@"; do
  case "$arg" in
    --device) device=true ;;
    --integration) integration=true ;;
    *) echo "unknown option $arg" >&2; exit 2 ;;
  esac
done
[ -n "$udid" ] || { echo "usage: $0 <booted-simulator-udid> [--device] [--integration]" >&2; exit 2; }
xcrun simctl list devices booted | grep -q "$udid" || { echo "simulator $udid is not booted" >&2; exit 2; }

cd "$example"
flutter pub get >/dev/null
flutter build ios --simulator --debug --config-only >/dev/null

bundle="$example/build/RunnerTests.xcresult"
rm -rf "$bundle"
echo "== RunnerTests"
if ! (cd ios && xcodebuild test \
  -workspace Runner.xcworkspace \
  -scheme Runner \
  -configuration Debug \
  -destination "id=$udid" \
  -only-testing:RunnerTests \
  -parallel-testing-enabled NO \
  -derivedDataPath "$example/build/dd" \
  -resultBundlePath "$bundle" 2>&1) > "$example/build/runner_tests.log"; then
  grep -E "error:|failed|Test Case.*failed" "$example/build/runner_tests.log" | head -40 || true
  tail -30 "$example/build/runner_tests.log"
  exit 1
fi
grep -E "Test Case .*(passed|failed)|Executed [0-9]+ tests?" "$example/build/runner_tests.log" | sort -u | tail -40

echo "== check_ios_min_os.sh"
fw="$(find "$example/build/dd/Build/Products" -type d -name 'danaview_secure_keys.framework' -path '*iphonesimulator*' | head -1)"
[ -n "$fw" ] || { echo "danaview_secure_keys.framework not found" >&2; exit 1; }
targets=("$fw")
if [ "$device" = true ]; then
  flutter build ios --no-codesign --release >/dev/null
  targets+=("$example/build/ios/iphoneos/Runner.app")
fi
bash "$root/scripts/ci/editor/check_ios_min_os.sh" "${targets[@]}"

if [ "$integration" = true ]; then
  echo "== integration_test round trip"
  flutter test integration_test/round_trip_test.dart -d "$udid"
fi
echo "run_ios_tests: OK"
