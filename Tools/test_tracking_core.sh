#!/bin/zsh
# The hand and tracking maths package's tests: plain `swift test` on the host, no Simulator, no
# device, warnings are errors. Exit code is swift test's. Build output lives off iCloud.
#   zsh Tools/test_tracking_core.sh [--coverage]
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_CORE_BUILD:-$HOME/Library/Developer/Afterglow/core-build}
cd "$P/app/Packages/AfterglowTrackingCore" || exit 1
extra=()
[[ "${1:-}" == "--coverage" ]] && extra=(--enable-code-coverage)
swift test -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" "${extra[@]}"
