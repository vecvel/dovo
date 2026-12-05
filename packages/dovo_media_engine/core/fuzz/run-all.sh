#!/bin/bash
# Runs every fuzz target (or the ones named) for a while each and lists what failed.
#
#   run-all.sh [-t seconds-per-target] [-j parallel-jobs] [-p] [target...]
#
# Inputs: seeds/<target> (committed) and corpus/<target> (local, grows as the fuzzer finds new
# paths; fill it from test media with seed-corpus.sh). Failures land in artifacts/<target>/,
# logs in logs/<target>.log.
#
# The C kernels are built with the address and undefined-behaviour sanitizers (and coverage) by
# an LLVM clang of the same major version as nightly Rust's: Apple's clang brings its own
# sanitizer runtime, which clashes with Rust's. It is Homebrew's llvm@<major> or llvm, or
# $SANITIZER_CLANG. -p builds the kernels' plain C paths instead of the arm64 vector ones (in
# target/plain-c), so the sanitizers check the code other CPUs run.
set -uo pipefail
cd "$(dirname "$0")"

secs=60
jobs=2
plain=
while getopts t:j:p opt; do
  case $opt in
    t) secs=$OPTARG ;;
    j) jobs=$OPTARG ;;
    p) plain=1 ;;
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

llvm=$(rustc +nightly -vV | sed -n 's/^LLVM version: \([0-9]*\).*/\1/p')
clang=${SANITIZER_CLANG:-}
if [ -z "$clang" ]; then
  for c in "$(brew --prefix 2>/dev/null)"/opt/{llvm@$llvm,llvm}/bin/clang; do
    if [ -x "$c" ] && "$c" --version | grep -q "version $llvm\."; then clang=$c; break; fi
  done
fi
if [ -z "$clang" ]; then
  echo "no clang of LLVM $llvm for the sanitized C kernels: brew install llvm@$llvm (or set SANITIZER_CLANG)"
  exit 1
fi
flags="-g -fsanitize=address,undefined -fno-sanitize-recover=undefined -fsanitize=fuzzer-no-link"
target_dir=target
if [ -n "$plain" ]; then
  flags="$flags -U__aarch64__"
  target_dir=target/plain-c
fi
CC=$clang DOVO_KERNEL_CFLAGS=$flags cargo +nightly fuzz build -O --debug-assertions --target-dir "$target_dir" \
  || exit 1
bin_dir="$target_dir/$(rustc +nightly -vV | sed -n 's/^host: //p')/release"

mkdir -p logs
run_one() {
  local t=$1
  mkdir -p "corpus/$t" "artifacts/$t"
  local dirs=("corpus/$t")
  [ -d "seeds/$t" ] && dirs+=("seeds/$t")
  # Memory: 2 GB resident, 512 MB per allocation. Time: 30 s per input (sanitized build).
  # Inputs up to 1 MB; JPEG files up to 64 KB (every byte is decoded three ways and written back).
  local max_len=1048576
  [ "$t" = image_jpeg ] && max_len=65536
  "$bin_dir/$t" "${dirs[@]}" \
    -max_total_time="$secs" -rss_limit_mb=2048 -malloc_limit_mb=512 -timeout=30 \
    -max_len=$max_len -detect_leaks=0 -artifact_prefix="artifacts/$t/" -print_final_stats=1 \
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
