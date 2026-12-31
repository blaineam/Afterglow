#!/bin/zsh
# Pictures of the plans' screen for App Review, one for each purchase with that one selected:
# app/screenshots/plans/<product id>.png. A Debug build in the Simulator, where there is no App Store
# catalogue: the screen shows the list prices in app/Afterglow/Plus/PlusCapture.swift, and nothing can be bought.
#   zsh Tools/capture_plans.sh
set -eu
P=${0:A:h:h}
BUNDLE=${AFTERGLOW_NATIVE_BUNDLE_ID:-com.wemiller.afterglow}
OUT=$P/app/screenshots/plans
PLANS=(plus.monthly plus.yearly plus.lifetime suite.playerwon.monthly suite.playerwon.yearly
       suite.ultimate.monthly2 suite.ultimate.yearly2 suite.ultimate.lifetime)
rm -rf $OUT; mkdir -p $OUT

# Builds, installs and runs it once.
zsh $P/Tools/native_build_and_run.sh --sim --ei plus 0 --ei passthrough 0 --ei plans com.wemiller.afterglow.plus.yearly | grep -E "error:|failed|launched" || true
# The simulator that script picks.
SIM=$(xcrun simctl list devices available | grep -E "iPhone 1[6-9] Pro Max" | grep -oE '[0-9A-F-]{36}' | tail -1)
[ -n "$SIM" ] || { echo "No iPhone Pro Max simulator" >&2; exit 1; }
xcrun simctl boot $SIM 2>/dev/null || true
xcrun simctl bootstatus $SIM -b >/dev/null
DATA=$(xcrun simctl get_app_container $SIM $BUNDLE data)
for plan in $PLANS; do
    id=com.wemiller.afterglow.$plan
    rm -f "$DATA/Documents/session.log"
    SIMCTL_CHILD_AFTERGLOW_plus=0 SIMCTL_CHILD_AFTERGLOW_passthrough=0 SIMCTL_CHILD_AFTERGLOW_plans=$id \
        xcrun simctl launch --terminate-running-process $SIM $BUNDLE -AppleLanguages "(en)" -AppleLocale en_US >/dev/null
    sleep 8
    grep -q "\[Plus\] Plans opened" "$DATA/Documents/session.log" || { echo "The plans did not open for $id" >&2; exit 1; }
    xcrun simctl io $SIM screenshot $OUT/$id.png >/dev/null 2>&1
    echo "  $id.png"
done
xcrun simctl terminate $SIM $BUNDLE 2>/dev/null || true
xcrun simctl shutdown $SIM >/dev/null 2>&1 || true
echo "== $OUT: look at each one before it goes to App Store Connect"
