#!/usr/bin/env bash
# OWNER: S4-Q
# EXTENDED: S4-Q2 (the restore check ignores iOS's launch snapshots)
#
# Runs the S4 E2E (integration_test/v12/s4/s4_pdf_tools_test.dart) on the owner's booted iPhone
# simulator without losing the Danaview app or its data there (owner 2026-11-22: one simulator,
# the iPhone 17 Pro, which the owner reviews on).
#
# `flutter test` uninstalls the app when it ends (its sandbox with it), and the scenario works in
# the app's real storage (library, saved signatures, preferences). So this script:
#   1. copies the installed Runner.app, its data container and its App Group container aside;
#   2. runs `flutter test --no-uninstall` with the S4 defines (no host driver: no screenshots);
#   3. terminates the app, reinstalls the copied Runner.app and puts the data and App Group
#      contents back exactly (rsync --delete), the preferences through cfprefsd;
#   4. checks that the binary and the data match the copies.
# It never boots, shuts down, erases or resets a simulator: the device must already be booted.
#
# Usage: integration_test/v12/s4/tool/run_s4_e2e_ios.sh [udid] [--flag-off]
#   default udid: 03808BF6-4E05-4FAD-8A27-94DE9CBA99E2 (the owner's iPhone 17 Pro)
# Needs: make_s4_docs.sh run first (build/e2e/s4_docs). Results: build/e2e/s4_out/<udid>, log
# build/e2e/s4_out/<udid>.log; check them with check_s4_outputs.py. bash 3.2 compatible.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
UDID="03808BF6-4E05-4FAD-8A27-94DE9CBA99E2"
FLAG=true
for a in "$@"; do
  case "$a" in
    --flag-off) FLAG=false ;;
    *) UDID="$a" ;;
  esac
done
APP_ID="com.vecvel.danaview"
GROUP_ID="group.com.vecvel.danaview"
DOCS="$ROOT/build/e2e/s4_docs"
OUT="$ROOT/build/e2e/s4_out/$UDID"
BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/s4_e2e_backup.XXXXXX")"

say() { echo "[run_s4_e2e_ios $(date +%H:%M:%S)] $*" >&2; }

xcrun simctl list devices booted | grep -q "($UDID) (Booted)" || { say "$UDID is not booted (this script never boots one)"; exit 2; }
[ -f "$DOCS/s4_report.pdf" ] || { say "run integration_test/v12/s4/tool/make_s4_docs.sh first"; exit 2; }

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
  --dart-define=DV_S4_DOCS="$DOCS" --dart-define=DV_S4_OUT="$OUT")
[ "$FLAG" = true ] && DEFINES+=(--dart-define=DANAVIEW_FILES_HOME=true)
say "flutter test (DANAVIEW_FILES_HOME=$FLAG) on $UDID; log $OUT.log"
set +e
(cd "$ROOT" && flutter test integration_test/v12/s4/s4_pdf_tools_test.dart -d "$UDID" --no-uninstall \
  "${DEFINES[@]}") > "$OUT.log" 2>&1
rc=$?
set -e
grep 'DV_E2E_REPORT' "$OUT.log" | sed 's/^.*DV_E2E_REPORT s4: /REPORT /' || true
tail -3 "$OUT.log"
exit $rc
