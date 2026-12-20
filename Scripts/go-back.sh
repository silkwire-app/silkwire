#!/bin/bash
# Emergency way back, for when Silkwire Staging won't open, is damaged or is missing.
# Puts the previous build and its matched library back, from the backup its update made.
# It runs the recovery helper kept beside this script in recovery-helper/, never the installed app's.
# Today's app and library are kept in a new "before-recovery" folder, never deleted.
#
# recovery-helper/build.txt: the build this script goes back from, and that helper's SHA-256.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd -P)
APPS=/Applications; HELPER="$HERE/recovery-helper/silkwire-staging-installer"; REHEARSAL=""; REST="Nothing changed."
stop() { echo; echo "$1 $REST"; exit 1; }
read -r BUILD HELPER_SHA < "$HERE/recovery-helper/build.txt" || stop "The recovery-helper folder is incomplete."
[ ${#BUILD} -eq 40 ] && [ ${#HELPER_SHA} -eq 64 ] || stop "recovery-helper/build.txt is damaged."
# Rehearsal only: both must be given, and the folder must be a marked throwaway.
if [ -n "${GO_BACK_REHEARSAL_APPS:-}${GO_BACK_REHEARSAL_HELPER:-}" ]; then
  APPS=${GO_BACK_REHEARSAL_APPS:?}; HELPER=${GO_BACK_REHEARSAL_HELPER:?}; REHEARSAL=1
  [ -e "$APPS/../THROWAWAY" ] || stop "Not a throwaway folder."
fi
[ -x "$HELPER" ] || stop "The recovery helper is missing from $HERE/recovery-helper."
[ -n "$REHEARSAL" ] || [ "$(/usr/bin/shasum -a 256 "$HELPER" | cut -d' ' -f1)" = "$HELPER_SHA" ] || stop "The recovery helper is not the one that came with this script."
# Empty unless it is a real revision: PlistBuddy prints its errors where the answer goes.
revision() { { /usr/libexec/PlistBuddy -c 'Print :SilkwireGitRevision' "$1/Contents/Info.plist" 2>/dev/null || true; } | grep -xE '[0-9a-f]{40}' || true; }
field() { /usr/bin/plutil -extract "$1" raw -o - - <<<"$2"; }

APP="$APPS/Silkwire Staging.app"; BACKUPS="$APPS/Silkwire Staging Backups"
if pgrep -f "^$APP/Contents/MacOS/Silkwire" >/dev/null; then stop "Silkwire Staging is still running. Quit it (or Force Quit it: Option-Command-Esc), then run this again."; fi

if [ -e "$BACKUPS/.operation-in-progress.json" ]; then
  echo "An earlier update or rollback was cut off. Putting back what it moved first…"
  "$HELPER" repair || { echo; echo "That could not be finished, and its record is kept. Don't open Silkwire Staging; show this window to the team."; exit 1; }
  REST="Only what was cut off was put back; nothing else changed."
fi
NOW=$(revision "$APP")
if [ ! -e "$APP" ]; then echo "Silkwire Staging is missing from Applications. That's fine; this puts the previous build there."
elif [ -z "$NOW" ]; then echo "The installed Silkwire Staging is damaged. It will be kept aside."
elif [ "$NOW" != "$BUILD" ]; then stop "The installed Silkwire Staging is build ${NOW:0:7}, not ${BUILD:0:7}, the one this script goes back from."; fi

BACKUP=""
for folder in "$BACKUPS/"*-before-install-*; do   # names start with the date, so the last match is the newest
  old=$(revision "$folder/Silkwire Staging.app")
  if [ -n "$old" ] && [ "$old" != "$BUILD" ] && [ -f "$folder/RecoveryPoint.json" ] && [ -d "$folder/Library" ]; then BACKUP=$folder; fi
done
[ -n "$BACKUP" ] || stop "There is no matched backup of an earlier build."
OLD="$BACKUP/Silkwire Staging.app"; BEFORE=$(revision "$OLD")

while :; do
  echo; echo "Checking which messages would leave the app. With a large library this can take several minutes…"
  REVIEW=$("$HELPER" review-restore "$OLD") || stop "The backup or the library could not be checked."
  APPROVAL=$(field approval "$REVIEW"); MANIFEST=$(field manifestSHA256 "$REVIEW")
  [ ${#APPROVAL} -eq 64 ] && [ ${#MANIFEST} -eq 64 ] || stop "The backup could not be checked."
  echo; echo "These would leave the app:"; echo; field list "$REVIEW"; echo
  field summary "$REVIEW"; echo
  echo "This puts back build ${BEFORE:0:7} and its library from this backup:"
  echo "  $(basename "$BACKUP")   (the time is UTC)"
  read -r -p "Type yes to go back: " answer || answer=""
  [ "$answer" = yes ] || stop "Stopped."
  echo; echo "Working. With a large library this can take 10 minutes or more, and may show nothing new for a while. Leave this window open."
  status=0; SILKWIRE_LIBRARY_RESTORE_APPROVAL=$APPROVAL "$HELPER" restore "$OLD" "$MANIFEST" || status=$?
  [ $status -ne 3 ] && break
  echo; echo "The library changed since that list was made. Here it is again."
done
if [ $status -ne 0 ] || [ "$(revision "$APP")" != "$BEFORE" ]; then
  echo; echo "Build ${BEFORE:0:7} is NOT in place. Don't open Silkwire Staging; show this window to the team."; exit 1
fi
echo; echo "Done. Build ${BEFORE:0:7} is back with its library. Open Silkwire Staging from Applications."
