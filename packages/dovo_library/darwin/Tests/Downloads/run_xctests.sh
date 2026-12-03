#!/usr/bin/env bash
# OWNER: LNK-02
#
# XCTests of dovo_library's link downloads (docs/v1.2/player/LINK_VIDEOS.md) without the Dovo app:
#
#   sim   (default) the Flutter-free core (Classes/Downloads/ without the channel) in a throwaway
#         Swift package, tested on the booted iPhone 17 Pro simulator against
#         `python3 -m http.server` on 127.0.0.1 serving a generated clip.mp4 and a large sparse
#         big.mp4. Override the simulator with DOVO_SIM_ID; nothing is booted, erased or installed
#         besides the test runner.
#   ios   type-checks every plugin source against Flutter.xcframework for the iOS Simulator SDK;
#         no simulator is used.
#
# The temporary directory and the server are removed on exit. Usage:
#   packages/dovo_library/darwin/Tests/Downloads/run_xctests.sh [sim|ios]
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
darwin="$(cd "$here/../.." && pwd)"
mode="${1:-sim}"

if [ "$mode" = "ios" ]; then
  flutter_root="${FLUTTER_ROOT:-$(cd "$(dirname "$(command -v flutter)")/.." && pwd)}"
  ios_fw="$flutter_root/bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64_x86_64-simulator"
  [ -d "$ios_fw/Flutter.framework" ] || { echo "Flutter.framework not found under $ios_fw (run flutter precache --ios)" >&2; exit 1; }
  all_sources=()
  while IFS= read -r f; do all_sources+=("$f"); done < <(find "$darwin/Classes" -name '*.swift' | sort)
  xcrun --sdk iphonesimulator swiftc -typecheck -target arm64-apple-ios15.0-simulator -F "$ios_fw" \
    -module-name dovo_library "${all_sources[@]}"
  echo "iOS type-check passed (dovo_library)"
  exit 0
fi

[ "$mode" = "sim" ] || { echo "unknown mode $mode (sim | ios)" >&2; exit 2; }
sim="${DOVO_SIM_ID:-03808BF6-4E05-4FAD-8A27-94DE9CBA99E2}"

work="$(mktemp -d "${TMPDIR:-/tmp}/dv_downloads_xctests.XXXXXX")"
server_pid=""
cleanup() {
  if [ -n "$server_pid" ]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/pkg/Sources/DovoDownloadsCore" "$work/pkg/Tests/DovoDownloadsCoreTests" "$work/www"
for f in "$darwin"/Classes/Downloads/LinkDownloadCore.swift "$darwin"/Classes/Downloads/LinkNetworkMonitor.swift; do ln -s "$f" "$work/pkg/Sources/DovoDownloadsCore/$(basename "$f")"; done
for f in "$here"/Core/*.swift; do ln -s "$f" "$work/pkg/Tests/DovoDownloadsCoreTests/$(basename "$f")"; done
cat > "$work/pkg/Package.swift" <<PKG
// swift-tools-version:5.7
import PackageDescription
let package = Package(
  name: "DovoDownloadsCore",
  platforms: [.iOS(.v15), .macOS(.v12)],
  products: [.library(name: "DovoDownloadsCore", targets: ["DovoDownloadsCore"])],
  targets: [
    .target(name: "DovoDownloadsCore"),
    .testTarget(name: "DovoDownloadsCoreTests", dependencies: ["DovoDownloadsCore"]),
  ]
)
PKG

# The served files: a small generated clip (random bytes; the core does not decode) and a large
# sparse file for cancel.
head -c 3145728 /dev/urandom > "$work/www/clip.mp4"
clip_size="$(stat -f %z "$work/www/clip.mp4")"
mkfile -n 512m "$work/www/big.mp4"

port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www" >"$work/server.log" 2>&1 &
server_pid=$!
for _ in $(seq 1 50); do
  if curl -fsS -o /dev/null "http://127.0.0.1:$port/clip.mp4" 2>/dev/null; then break; fi
  sleep 0.1
done

export TEST_RUNNER_DOVO_TEST_BASE_URL="http://127.0.0.1:$port"
export TEST_RUNNER_DOVO_TEST_CLIP_SIZE="$clip_size"
(cd "$work/pkg" && xcodebuild test -scheme DovoDownloadsCore -destination "id=$sim" \
  -derivedDataPath "$work/dd" 2>&1) > "$work/test.log" || true
grep -E "Test Case.*(passed|failed|skipped)|error:|Executed|\*\* TEST" "$work/test.log" || tail -40 "$work/test.log"
if grep -q "TEST SUCCEEDED\|with 0 failures" "$work/test.log" && ! grep -qE "error:|TEST FAILED| failed \(" "$work/test.log"; then exit 0; fi
tail -40 "$work/test.log"
exit 1
