#!/bin/bash
# Runs every fuzz target (or the ones named) for a while each and lists what failed.
#
#   run-all.sh [-t seconds-per-target] [-j parallel-jobs] [target...]
#
# Inputs: seeds/<target> (committed) and corpus/<target> (local, grows as the fuzzer finds new
# paths; fill it from test media with seed-corpus.sh). Failures land in artifacts/<target>/,
# logs in logs/<target>.log.
set -uo pipefail
cd "$(dirname "$0")"

secs=60
jobs=2
while getopts t:j: opt; do
  case $opt in
    t) secs=$OPTARG ;;
    j) jobs=$OPTARG ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [ $# -gt 0 ]; then
  targets=("$@")
else
  targets=()
  for f in fuzz_targets/*.rs; do targets+=("$(basename "$f" .rs)"); done
fi

cargo +nightly fuzz build -O --debug-assertions || exit 1
bin_dir="target/$(rustc +nightly -vV | sed -n 's/^host: //p')/release"

mkdir -p logs
run_one() {
  local t=$1
  mkdir -p "corpus/$t" "artifacts/$t"
  local dirs=("corpus/$t")
  [ -d "seeds/$t" ] && dirs+=("seeds/$t")
  # Memory: 2 GB resident, 512 MB per allocation. Time: 30 s per input (sanitized build).
  "$bin_dir/$t" "${dirs[@]}" \
    -max_total_time="$secs" -rss_limit_mb=2048 -malloc_limit_mb=512 -timeout=30 \
    -max_len=1048576 -detect_leaks=0 -artifact_prefix="artifacts/$t/" -print_final_stats=1 \
    > "logs/$t.log" 2>&1
  local status=$?
  if [ $status -eq 0 ]; then
    echo "ok     $t"
  else
    local what
    what=$(grep -m1 -E "panicked at|ERROR: (AddressSanitizer|libFuzzer)" "logs/$t.log" | cut -c1-160)
    echo "FAILED $t: $what"
    ls "artifacts/$t" | sed "s|^|         artifacts/$t/|"
  fi
}
export -f run_one
export secs bin_dir

start=$(date +%s)
printf '%s\n' "${targets[@]}" | xargs -P "$jobs" -I{} bash -c 'run_one {}' | tee logs/summary.txt
echo "${#targets[@]} targets, ${secs}s each, $(( $(date +%s) - start ))s in all"
! grep -q '^FAILED' logs/summary.txt
