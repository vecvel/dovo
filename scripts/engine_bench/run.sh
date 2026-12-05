#!/usr/bin/env bash
# Measures the engine on the iPhone: builds Dovo with the benchmark (DOVO_ENGINE_BENCH), installs
# it, copies the test set into the app's caches, runs it and prints the results. Keep the phone
# unlocked and plugged in while it runs. --image measures the image engine instead (pictures made
# from the test media's image folder; apple/Bench/ImageBench.swift).
#
# Usage: scripts/engine_bench/run.sh [--image] [--no-build] [--no-copy] [device id]
#   DOVO_TEST_MEDIA     the test media (default ~/Desktop/vecvel/dovo-test-media)
#   DOVO_PARITY_BASELINE the reader baseline used to pick the files (~/Desktop/vecvel/dovo-parity/baseline)
#   DOVO_BENCH_OUT      where results go (default $TMPDIR/dovo-engine-bench)
set -euo pipefail

build=1 copy=1 image=0
while [[ "${1:-}" == --* ]]; do
  case "$1" in
    --no-build) build=0 ;;
    --no-copy) copy=0 ;;
    --image) image=1 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
device="${1:-00008150-001A7C140C92401C}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
media="${DOVO_TEST_MEDIA:-$HOME/Desktop/vecvel/dovo-test-media}"
baseline="${DOVO_PARITY_BASELINE:-$HOME/Desktop/vecvel/dovo-parity/baseline}"
out="${DOVO_BENCH_OUT:-${TMPDIR:-/tmp}/dovo-engine-bench}"
bundle=com.vecvel.dovo
remote=Library/Caches/engine-bench
argument=--dovo-engine-bench
if [ "$image" = 1 ]; then
  out="${DOVO_BENCH_OUT:-${TMPDIR:-/tmp}/dovo-image-bench}"
  remote=Library/Caches/image-bench
  argument=--dovo-image-bench
fi
mkdir -p "$out"

if [ "$build" = 1 ]; then
  # Flutter hands FLUTTER_XCODE_* to xcodebuild as build settings, for every target.
  FLUTTER_XCODE_SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) DOVO_ENGINE_BENCH' "$repo/scripts/build_phone.sh" "$device"
  if ! grep -rqa -- "--dovo-engine-bench" "$repo/build/ios/iphoneos/Runner.app"; then
    echo "the build has no benchmark (DOVO_ENGINE_BENCH did not reach the engine)" >&2
    exit 1
  fi
fi

if [ "$copy" = 1 ] && [ "$image" = 1 ]; then
  "$here/image_media.sh" "$media/image" "$out/media"
  xcrun devicectl device copy to --device "$device" --domain-type appDataContainer \
    --domain-identifier "$bundle" --source "$out/media" --destination "$remote/media" \
    --remove-existing-content true >/dev/null
elif [ "$copy" = 1 ]; then
  python3 "$here/select.py" "$media" "$baseline" "$out/files.txt"
  rm -rf "$out/media"
  mkdir -p "$out/media"
  rsync -a --files-from="$out/files.txt" "$media/" "$out/media/"
  xcrun devicectl device copy to --device "$device" --domain-type appDataContainer \
    --domain-identifier "$bundle" --source "$out/media" --destination "$remote/media" \
    --remove-existing-content true >/dev/null
fi

total=$(find "$out/media" -type f | wc -l | tr -d ' ')
rm -f "$out/results.json" "$out/done.json"
# The phone's clock may run a little behind the Mac's: allow a minute.
launched=$(date -u -v-60S +%Y-%m-%dT%H:%M:%SZ)
xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle" "$argument" >/dev/null
echo "running on the phone: $total files"
fetch() {
  xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
    --domain-identifier "$bundle" --source "$remote/$1" --destination "$out/$1" >/dev/null 2>&1
}
if [ "$image" = 1 ]; then
  until fetch done.json && python3 -c "import json,sys;sys.exit(json.load(open(sys.argv[1])).get('started','')<sys.argv[2])" "$out/done.json" "$launched"; do
    sleep 10
  done
  python3 "$here/image_report.py" "$out/done.json"
  exit 0
fi
# done.json from an earlier run may still be on the phone: wait for one this run started, with
# every file in it.
finished() {
  fetch done.json && python3 -c "import json,sys;d=json.load(open(sys.argv[1]));sys.exit(d.get('started','')<sys.argv[3] or len(d['files'])<int(sys.argv[2]))" "$out/done.json" "$total" "$launched"
}
while ! finished; do
  sleep 20
  if fetch results.json; then
    printf '\r%s of %s files' "$(python3 -c "import json,sys;print(len(json.load(open(sys.argv[1]))['files']))" "$out/results.json")" "$total"
  fi
done
echo
fetch results.json
python3 "$here/report.py" "$out/results.json"
