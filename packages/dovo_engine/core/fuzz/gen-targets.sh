#!/bin/bash
# Writes fuzz_targets/*.rs and the [[bin]] list in Cargo.toml: one target per entry of
# READER_TARGETS and DECODER_TARGETS in src/lib.rs, IMAGE_TARGETS in src/image.rs, DRAW_TARGETS
# in src/draw.rs, FONT_TARGETS in src/font.rs, PDF_TARGETS in src/pdf.rs and KERNEL_TARGETS in
# src/kernels/mod.rs.
# Run after adding an entry there.
set -euo pipefail
cd "$(dirname "$0")"

rm -f fuzz_targets/*.rs
mkdir -p fuzz_targets

target() { # name harness-function
  cat > "fuzz_targets/$1.rs" <<EOF
#![no_main]

use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    dovo_core_fuzz::$2("$1", data);
});
EOF
}

for t in $(grep -oE '^    "reader_[a-z0-9_]+",' src/lib.rs | cut -d'"' -f2); do
  target "$t" fuzz_reader
done
for t in $(grep -oE 'name: "(audio|video)_[a-z0-9_]+"' src/lib.rs | cut -d'"' -f2); do
  target "$t" fuzz_decoder
done
for t in $(grep -oE '^    "(image|compress)_[a-z0-9_]+",' src/image.rs | cut -d'"' -f2); do
  target "$t" fuzz_image
done
for t in $(grep -oE '"draw_[a-z0-9_]+"' src/draw.rs | cut -d'"' -f2 | sort -u); do
  target "$t" fuzz_draw
done
for t in $(grep -oE '^    "font_[a-z0-9_]+",' src/font.rs | cut -d'"' -f2); do
  target "$t" fuzz_font
done
for t in $(grep -oE '"pdf_[a-z0-9_]+"' src/pdf.rs | cut -d'"' -f2 | sort -u); do
  target "$t" fuzz_pdf
done
for t in $(grep -oE '^    \("kernel_[a-z0-9_]+",' src/kernels/mod.rs | cut -d'"' -f2); do
  target "$t" fuzz_kernel
done

# Cargo.toml: everything up to the marker stays, the [[bin]] list after it is rewritten.
sed -i '' '/^# Targets (gen-targets.sh)/,$d' Cargo.toml
echo '# Targets (gen-targets.sh)' >> Cargo.toml
for f in fuzz_targets/*.rs; do
  n=$(basename "$f" .rs)
  printf '\n[[bin]]\nname = "%s"\npath = "fuzz_targets/%s.rs"\nrequired-features = ["libfuzzer-sys"]\ntest = false\ndoc = false\nbench = false\n' "$n" "$n" >> Cargo.toml
done
echo "$(ls fuzz_targets | wc -l | tr -d ' ') targets"
