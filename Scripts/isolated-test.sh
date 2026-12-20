#!/bin/bash
# Test isolation (Nov 30). Runs native suites through Scripts/test.swift inside the OS sandbox in
# Scripts/isolated-test.sb, around the WHOLE command: the toolchain's swift (started directly, not
# through xcrun), the runner, the compiler, every suite and their children.
#
# File reads and writes are allow-lists:
# - READ only this checkout, the selected developer tools, system frameworks and libraries, and this
#   run's private folder (plus the metadata of the folders above them).
# - WRITE only this run's private folder (HOME, TMPDIR, module caches) and this checkout's output/.
# - No keychain, WebKit, preferences service (cfprefsd), Apple Events or network.
# If the build or a test needs anything else, the run fails and the log names it. Inside each suite,
# TestIsolation keeps every destination in a fresh synthetic root and stops the suite if it can't.
#
# It exits with Scripts/test.swift's own status: 0 only when every suite passed, 77 when any suite
# was skipped or unavailable, anything else a failure. It never turns a failure into 0. It runs no
# credential, keychain or network probes.
#
# Usage: Scripts/isolated-test.sh <log-folder> <SuiteTests> [<SuiteTests>...]
# Set SILKWIRE_ISOLATION_FORCE_FAILURE=1 to pass that switch to the suites (TestIsolationTests uses it
# to prove a failure exits non-zero).
set -u
here=$(cd "$(dirname "$0")" && pwd -P)
src=$(cd "$here/.." && pwd -P)
[ $# -ge 2 ] || { echo "usage: $0 <log-folder> <SuiteTests> [<SuiteTests>...]" >&2; exit 2; }
out=$1; shift
for suite in "$@"; do
  [[ "$suite" =~ ^[A-Za-z][A-Za-z0-9]*Tests$ ]] || { echo "not a suite name: $suite" >&2; exit 2; }
done
mkdir -p "$out" || exit 2
[ -z "$(ls -A "$out")" ] || { echo "log folder is not empty: $out" >&2; exit 2; }

# The selected developer tools, found the way Scripts/test.swift finds them (never through xcrun).
developer=$(cd /var/db/xcode_select_link 2>/dev/null && pwd -P) || developer=/Library/Developer/CommandLineTools
if [ -x "$developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift" ] && [ -d "$developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk" ]; then
  swift="$developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift"; sdk="$developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
elif [ -x "$developer/usr/bin/swift" ] && [ -d "$developer/SDKs/MacOSX.sdk" ]; then
  swift="$developer/usr/bin/swift"; sdk="$developer/SDKs/MacOSX.sdk"
else
  echo "no Apple Swift toolchain and macOS SDK under $developer" >&2; exit 2
fi
case "$developer" in
  */Contents/Developer) toolroot=${developer%/Contents/Developer} ;;   # the whole Xcode.app bundle
  *) toolroot=$developer ;;
esac
toolroot=$(cd "$toolroot" && pwd -P) || exit 2

private=$(/usr/bin/mktemp -d /private/tmp/silkwire-isolated-test.XXXXXXXX) || exit 2
private=$(cd "$private" && pwd -P) || exit 2
mkdir -m 700 "$private/home" "$private/tmp" "$private/tmp/module-cache" || exit 2

# Metadata (stat/readlink) only, for "/" and every folder above an allowed read location.
metadata="(literal \"/\")"
for place in "$src" "$toolroot" "$private" /usr/lib /usr/share /private/var/db/dyld /private/var/db/timezone /private/etc/localtime /private/var/db/xcode_select_link; do
  dir=$place
  while [ "$dir" != "/" ]; do
    dir=$(dirname "$dir")
    [ "$dir" = "/" ] && break
    case "$metadata" in *"(literal \"$dir\")"*) ;; *) metadata="$metadata (literal \"$dir\")" ;; esac
  done
done

profile="$private/isolated-test.sb"
/usr/bin/sed -e "s|@SRC@|$src|g" -e "s|@TOOLROOT@|$toolroot|g" -e "s|@PRIVATE@|$private|g" -e "s|@METADATA@|$metadata|g" \
  "$here/isolated-test.sb" > "$profile" || exit 2
! /usr/bin/grep -q "@[A-Z]*@" "$profile" || { echo "the sandbox profile has an unfilled placeholder" >&2; exit 2; }
force=()
[ "${SILKWIRE_ISOLATION_FORCE_FAILURE:-}" = "1" ] && force=(SILKWIRE_ISOLATION_FORCE_FAILURE=1)
{
  printf 'checkout=%s\nrevision=%s\nprivate folder=%s (HOME %s/home, TMPDIR %s/tmp, module caches %s/tmp/module-cache)\nforce failure=%s\n' \
    "$src" "$(cd "$src" && /usr/bin/git rev-parse HEAD 2>/dev/null || echo unknown)" "$private" "$private" "$private" "$private" "${force[*]:-no}"
  printf 'swift=%s\nSDKROOT=%s\nDEVELOPER_DIR=%s\n' "$swift" "$sdk" "$developer"
  printf 'command (whole command inside sandbox-exec): %s -module-cache-path %s/tmp/module-cache %s/Scripts/test.swift %s\n' "$swift" "$private" "$src" "$*"
  printf '\nMAY READ: %s, %s, %s, /System, /usr/lib, /usr/share, /private/var/db/dyld, /private/var/db/timezone, /private/etc/localtime, /private/var/db/xcode_select_link, the /var /tmp /etc links, /dev\n' "$src" "$toolroot" "$private"
  printf 'MAY READ METADATA ONLY: %s\n' "$metadata"
  printf 'MAY WRITE: %s, %s/output, /dev\n' "$private" "$src"
} > "$out/command.txt"
cp "$profile" "$out/isolated-test.sb"
cd "$src" || exit 2
/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$private/home" CFFIXED_USER_HOME="$private/home" TMPDIR="$private/tmp/" \
  SDKROOT="$sdk" DEVELOPER_DIR="$developer" CLANG_MODULE_CACHE_PATH="$private/tmp/module-cache" \
  LC_ALL=en_US.UTF-8 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0 ${force[@]+"${force[@]}"} \
  /usr/bin/sandbox-exec -f "$profile" "$swift" -module-cache-path "$private/tmp/module-cache" "$src/Scripts/test.swift" "$@" > "$out/output.log" 2>&1
status=$?
echo "$status" > "$out/exit"
echo "Scripts/test.swift exited $status (0 pass; 77 skipped or unavailable; anything else failed). Log: $out/output.log"
exit "$status"
