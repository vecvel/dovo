#!/bin/sh
# Replays every input in tool/native_codecs/regress/ (damaged files that once trapped, hung or ran
# out of memory, minimised with minimise.py and gzipped) through the harness's `replay` mode, each
# in its own process with the fuzzer's limits. Every one must end cleanly (exit 0).
#
#   tool/native_codecs/regress.sh <harness binary>
#
# Names: <what>.<ext>.bin.gz is a reader input (the file extension picks the reader); <what>.dvpk.gz
# a decoder packet bundle.
set -u
harness="$1"
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/dovo_regress.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
total=0
failed=0
for input in "$here"/regress/*.gz; do
  [ -e "$input" ] || continue
  name="$(basename "$input" .gz)"
  gunzip -c "$input" > "$tmp/$name"
  case "$name" in
    *.dvpk) mode=decoder ;;
    *) mode=reader ;;
  esac
  total=$((total + 1))
  "$harness" replay "$mode" "$tmp/$name" --seconds 10 --mb 768 > "$tmp/out" 2>&1
  status=$?
  result="$(tail -1 "$tmp/out")"
  if [ "$status" -eq 0 ]; then
    echo "ok      $name: $result"
  else
    failed=$((failed + 1))
    echo "FAILED  $name: exit $status $result"
  fi
done
echo "regress: $total inputs, $failed failed"
[ "$failed" -eq 0 ]
