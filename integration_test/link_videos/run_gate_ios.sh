#!/usr/bin/env bash
# TEMPORARY (LINK_VIDEOS.md Gate smoke; deleted after the run). Same procedure as
# integration_test/v12/s5/tool/run_s5_e2e_ios.sh: copies the installed app, its data and App Group
# aside, runs the smoke with `flutter test --no-uninstall` and the S1–S5 defines, then reinstalls
# the copied app and puts the data back. Never boots, erases or resets a simulator.
# Usage: run_gate_ios.sh <base-url> <served-dir> <log>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
UDID="03808BF6-4E05-4FAD-8A27-94DE9CBA99E2"
APP_ID="com.vecvel.dovo"
GROUP_ID="group.com.vecvel.dovo"
BASE="$1"; SERVED="$2"; LOG="$3"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/lnk_gate_backup.XXXXXX")"

say() { echo "[run_gate_ios $(date +%H:%M:%S)] $*" >&2; }

xcrun simctl list devices booted | grep -q "($UDID) (Booted)" || { say "$UDID is not booted"; exit 2; }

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

set +e
(cd "$ROOT" && flutter test integration_test/link_videos/link_videos_gate_test.dart -d "$UDID" --no-uninstall \
  --dart-define=DOVO_EDITOR=true --dart-define=DOVO_FILES_HOME=true --dart-define=DOVO_AUTO_CAPTIONS=true \
  --dart-define=DV_LNK_BASE="$BASE" --dart-define=DV_LNK_SERVED="$SERVED") > "$LOG" 2>&1
rc=$?
set -e
grep 'DV_LNK_REPORT' "$LOG" | sed 's/^.*DV_LNK_REPORT /REPORT /' || true
tail -4 "$LOG"
exit $rc
