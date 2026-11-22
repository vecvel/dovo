#!/usr/bin/env bash
# OWNER: S5-Q
#
# Runs the S5 E2E (integration_test/v12/s5/s5_rich_subtitles_test.dart) on the owner's booted iPhone
# simulator without losing the Danaview app or its data there (owner 2026-11-22: one simulator,
# the iPhone 17 Pro, which the owner reviews on). Same procedure as S4-Q's run_s4_e2e_ios.sh:
#   1. copies the installed Runner.app, its data container and its App Group container aside;
#   2. runs `flutter test --no-uninstall` with the S5 build's defines (DANAVIEW_EDITOR,
#      DANAVIEW_AUTO_CAPTIONS, DANAVIEW_FILES_HOME on; DANAVIEW_AI_STUDIO off) and the local inputs:
#      the ENG-05 media, the Whisper tiny model + VAD from ~/danaview-models (no download), the
#      SRT/VTT v2 fixtures and the OFL font fixture of danaview_editor_core;
#   3. terminates the app, reinstalls the copied Runner.app and puts the data and App Group
#      contents back exactly (rsync --delete), the preferences through cfprefsd;
#   4. checks that the binary and the data match the copies.
# It never boots, shuts down, erases or resets a simulator: the device must already be booted.
#
# Usage: integration_test/v12/s5/tool/run_s5_e2e_ios.sh [udid]
#   default udid: 03808BF6-4E05-4FAD-8A27-94DE9CBA99E2 (the owner's iPhone 17 Pro)
# Results: build/e2e/s5_out/<udid> (exported video, VTT, SRT, manifest.json), log
# build/e2e/s5_out/<udid>.log. bash 3.2 compatible.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
UDID="03808BF6-4E05-4FAD-8A27-94DE9CBA99E2"
for a in "$@"; do UDID="$a"; done
APP_ID="com.vecvel.danaview"
GROUP_ID="group.com.vecvel.danaview"
MEDIA="$ROOT/packages/danaview_editor_engine/test_fixtures/media"
MODELS="${DV_E2E_MODELS:-$HOME/danaview-models}"
SUBS="$ROOT/packages/danaview_editor_core/test/fixtures/subtitles_v2"
FONT="$ROOT/packages/danaview_editor_core/test/fixtures/fonts/BebasNeue-Regular.ttf"
OUT="$ROOT/build/e2e/s5_out/$UDID"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/s5_e2e_backup.XXXXXX")"

say() { echo "[run_s5_e2e_ios $(date +%H:%M:%S)] $*" >&2; }

xcrun simctl list devices booted | grep -q "($UDID) (Booted)" || { say "$UDID is not booted (this script never boots one)"; exit 2; }
[ -f "$MODELS/ggml-tiny-q5_1.bin" ] && [ -f "$MODELS/ggml-silero-v6.2.0.bin" ] || { say "stage the tiny model and the VAD in $MODELS"; exit 2; }
[ -f "$MEDIA/speech_10s.m4a" ] && [ -f "$SUBS/styles.vtt" ] && [ -f "$FONT" ] || { say "missing local fixtures"; exit 2; }

HAD_APP=false
if APP="$(xcrun simctl get_app_container "$UDID" "$APP_ID" app 2>/dev/null)"; then
  HAD_APP=true
  DATA="$(xcrun simctl get_app_container "$UDID" "$APP_ID" data)"
  GROUP="$(xcrun simctl get_app_container "$UDID" "$APP_ID" "$GROUP_ID" 2>/dev/null || true)"
  say "copying the installed app aside into $BACKUP"
  ditto "$APP" "$BACKUP/Runner.app"
  ditto "$DATA" "$BACKUP/data"
  if [ -n "$GROUP" ]; then ditto "$GROUP" "$BACKUP/group"; fi
fi

restore() {
  [ "$HAD_APP" = true ] || return 0
  say "restoring the app, its data and its App Group container"
  xcrun simctl terminate "$UDID" "$APP_ID" >/dev/null 2>&1 || true
  xcrun simctl install "$UDID" "$BACKUP/Runner.app"
  local d g p
  d="$(xcrun simctl get_app_container "$UDID" "$APP_ID" data)"
  rsync -a --delete "$BACKUP/data/" "$d/"
  if [ -d "$BACKUP/group" ]; then
    g="$(xcrun simctl get_app_container "$UDID" "$APP_ID" "$GROUP_ID")"
    rsync -a --delete "$BACKUP/group/" "$g/"
  fi
  p="Library/Preferences/$APP_ID.plist"
  if [ -f "$BACKUP/data/$p" ]; then
    xcrun simctl spawn "$UDID" defaults import "$d/${p%.plist}" "$BACKUP/data/$p"
  fi
  # iOS writes new launch snapshots (Library/SplashBoard) whenever the app is installed or
  # launched; they are system caches, not the app's data, so the check leaves them out.
  if diff -rq -x SplashBoard "$BACKUP/data" "$d" >/dev/null && cmp -s "$BACKUP/Runner.app/Runner" \
      "$(xcrun simctl get_app_container "$UDID" "$APP_ID" app)/Runner"; then
    say "restored: binary and data match the copies; removing $BACKUP"
    rm -rf "$BACKUP"
  else
    say "WARNING: the restored app differs from the copy; the copy stays in $BACKUP"
    return 1
  fi
}
trap restore EXIT

rm -rf "$OUT"
mkdir -p "$OUT"
DEFINES=(--dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true
  --dart-define=DANAVIEW_FILES_HOME=true --dart-define=DV_E2E_FIXTURES="$MEDIA" --dart-define=DV_E2E_MODELS="$MODELS"
  --dart-define=DV_S5_SUBS="$SUBS" --dart-define=DV_S5_FONT="$FONT" --dart-define=DV_S5_OUT="$OUT")
say "flutter test (S5 build set) on $UDID; log $OUT.log"
set +e
(cd "$ROOT" && flutter test integration_test/v12/s5/s5_rich_subtitles_test.dart -d "$UDID" --no-uninstall \
  "${DEFINES[@]}") > "$OUT.log" 2>&1
rc=$?
set -e
grep 'DV_E2E_REPORT' "$OUT.log" | sed 's/^.*DV_E2E_REPORT s5: /REPORT /' || true
tail -3 "$OUT.log"
exit $rc
