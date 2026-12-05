#!/usr/bin/env bash
# Makes the image benchmark's pictures from the test media's image folder: a 48 MP JPEG, the same
# picture at 12 MP as JPEG, PNG, LZW TIFF and HEIC, a 48 MP HEIC, a lossy and a lossless WebP, a
# GIF, and a photo with a subject for the mask.
#
# Usage: image_media.sh <test media image folder> <output folder>
set -euo pipefail
src="$1" out="$2"
rm -rf "$out"
mkdir -p "$out"
big="$src/large/tiles48mp-s2v2-base.jpg"
cp "$big" "$out/jpeg48.jpg"
sips -s format jpeg -s formatOptions 92 --resampleWidth 4032 "$big" --out "$out/jpeg12.jpg" >/dev/null
sips -s format png "$out/jpeg12.jpg" --out "$out/png12.png" >/dev/null
sips -s format tiff -s formatOptions lzw "$out/jpeg12.jpg" --out "$out/tiff12.tif" >/dev/null
sips -s format heic "$out/jpeg12.jpg" --out "$out/heic12.heic" >/dev/null
sips -s format heic "$big" --out "$out/heic48.heic" >/dev/null
cp "$src/suites/webp-testdata/bryce.webp" "$out/lossy.webp"
cp "$src/suites/webp-testdata/lossless_big_random_alpha.webp" "$out/lossless.webp"
cp "$src/suites/gif/gen-large.gif" "$out/picture.gif"
cp "$src/suites/kodak/kodim23.png" "$out/subject.png"
