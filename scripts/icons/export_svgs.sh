#!/usr/bin/env bash
# Writes every DovoIcons drawing to assets/icons/svg/<name>.svg, the design reference copy of
# the icon set, and removes files of icons that no longer exist. The Dart path data in
# packages/dovo_ui_kit/lib/src/icons/dovo_icons.dart is the source; the kit's
# icon_svg_export_test fails whenever the two differ, so run this after changing an icon.
#
# Usage: bash scripts/icons/export_svgs.sh
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo/packages/dovo_ui_kit"
flutter test test/icons/icon_svg_export_test.dart --update-goldens
