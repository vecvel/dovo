#!/bin/bash
# Fills corpus/ (local, not committed) from the test media on this machine: small files and the
# heads of larger ones for the readers, each track's configuration and first packets for the
# decoders.
#
#   seed-corpus.sh [media-dir]     (default ~/Desktop/vecvel/dovo-test-media)
set -euo pipefail
cd "$(dirname "$0")"
media=${1:-$HOME/Desktop/vecvel/dovo-test-media}
[ -d "$media" ] || { echo "no media folder at $media"; exit 1; }
cargo run --quiet --release --no-default-features --example make_seeds -- media "$media" corpus
