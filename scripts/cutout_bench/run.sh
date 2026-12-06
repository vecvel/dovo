#!/usr/bin/env bash
# Scores background removal on this Mac against photos with true mattes: the platform's subject
# matte as the app gets it on iOS (Vision), then the engine's cut-out made from it. See
# make_set.py for the cases and score.py for the numbers.
#
# Usage: scripts/cutout_bench/run.sh [matting set]
#   matting set       photos with true mattes (default $DOVO_TEST_MEDIA/image/matting/set)
#   DOVO_TEST_MEDIA   the test media (default ~/Desktop/vecvel/dovo-test-media)
#   DOVO_CUTOUT_OUT   where cases, mattes and scores go (default $TMPDIR/dovo-cutout-bench)
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
media="${DOVO_TEST_MEDIA:-$HOME/Desktop/vecvel/dovo-test-media}"
set="${1:-$media/image/matting/set}"
out="${DOVO_CUTOUT_OUT:-${TMPDIR:-/tmp}/dovo-cutout-bench}"
cases="$out/cases"
mattes="$out/mattes"
mkdir -p "$out" "$mattes"

(cd "$repo/packages/dovo_engine/core" && cargo build --release -q -p dovo_image --example imagetool)
tool="$repo/packages/dovo_engine/core/target/release/examples/imagetool"
swiftc -O "$here/platform_masks.swift" -o "$out/platform_masks"

[[ -f "$cases/cases.json" ]] || python3 "$here/make_set.py" "$set" "$cases"
pictures=()
while IFS= read -r case; do pictures+=("$cases/$case.png"); done < <(python3 -c "
import json, sys
for c in json.load(open(sys.argv[1])): print(c['case'])" "$cases/cases.json")
"$out/platform_masks" "$mattes" "${pictures[@]}"

total=0
while IFS=' ' read -r case keep; do
  ms=$("$tool" cutout "$mattes/$case.pam" "$mattes/$case.subject.pam" "$mattes/$case.text.pam" "$mattes/$case.cutout.pam" $keep)
  total=$(python3 -c "print($total + $ms)")
done < <(python3 -c "
import json, sys
for c in json.load(open(sys.argv[1])): print(c['case'], 'keep-text' if c['keep_text'] else '')" "$cases/cases.json")
echo "cut-out time: $total ms for ${#pictures[@]} pictures"
python3 "$here/score.py" "$cases" "$mattes"
