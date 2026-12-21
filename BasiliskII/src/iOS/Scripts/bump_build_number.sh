#!/bin/zsh
# Build number (build pre-action of the schemes).
#
# Writes a new build number yyyyMMdd.HHmmss (local time) to Config/BuildNumber.xcconfig. Scheme pre-actions run
# before the build system reads the build settings, so the number already applies to the build being started.
# KEEP_BUILD_NUMBER = YES in that file keeps the number for one build; the switch is then reset to NO.
#
# Xcode neither shows the output of a pre-action nor stops the build if it fails, hence the log file.
set -euo pipefail

LOG="/tmp/${PROJECT_NAME:-xcode}-build-number.log"
exec > "$LOG" 2>&1
print -- "$(date '+%Y-%m-%d %H:%M:%S') ${SCHEME_NAME:-no scheme}"

FILE="${PROJECT_DIR:-${0:A:h:h}}/Config/BuildNumber.xcconfig"

setting() { # name → value in FILE, empty if missing
  [[ -f "$FILE" ]] || return 0
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*([A-Za-z0-9.]+).*/\1/p" "$FILE" | tail -n 1
}

number=$(setting CURRENT_PROJECT_VERSION)
keep=$(setting KEEP_BUILD_NUMBER)

if [[ "${keep:u}" == (YES|TRUE|1) && "$number" == <->.<-> ]]; then
  print -- "keeping build number $number"
else
  number=$(date '+%Y%m%d.%H%M%S')
  print -- "new build number $number"
fi

cat > "$FILE" <<END
// Written by Scripts/bump_build_number.sh before every build (build pre-action of the schemes).
//
// Every build gets a new number. To keep the current one for the NEXT build only (e.g. the Mac app after the
// iOS app), set KEEP_BUILD_NUMBER = YES and save; the script then resets it to NO.

KEEP_BUILD_NUMBER = NO
CURRENT_PROJECT_VERSION = $number
END
