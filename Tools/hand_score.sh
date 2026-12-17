#!/bin/zsh
# The synthetic hand scorer (docs/plans/hand-tracking.md, M1): seeded scenes through the real solver,
# metrics, and a baseline of today's behaviour. No Simulator, no device.
#   zsh Tools/hand_score.sh            # print the table
#   zsh Tools/hand_score.sh check      # exit 1 if a gated metric is over 5% worse than the baseline
#   zsh Tools/hand_score.sh baseline   # rewrite the baseline (commit it with the reason)
#   zsh Tools/hand_score.sh list       # the scenarios
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_CORE_BUILD:-$HOME/Library/Developer/Afterglow/core-build}
BASE=$P/app/Packages/AfterglowTrackingCore/Baselines/hands-baseline.json
cd "$P/app/Packages/AfterglowTrackingCore" || exit 1
case "${1:-run}" in
    check) swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" handeval check "$BASE" ;;
    baseline) swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" handeval baseline "$BASE" ;;
    *) swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" handeval "$@" ;;
esac
