#!/bin/sh
# Xcode build phase: puts the Miller Suite's registry (the bundle ids of the apps that may sell
# Player Won and Miller Ultimate) into the app. The list is private, so it is never in the
# repository. A build without it works, and knows only Afterglow's own plans; an archive without
# it is refused, because people who bought a bundle in another app would meet the locks.
OUT="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/MillerSuiteRegistry.json"
rm -f "$OUT"
# Xcode Cloud leaves it in a file (ci_scripts/ci_pre_xcodebuild.sh); a Mac has it beside the apps.
for SOURCE in "$SRCROOT/.suite-registry.json" "$MILLER_SUITE_REGISTRY" "$SRCROOT/../../_private/miller-suite-registry.json" "$HOME/Documents/mine/Personal/Apps/_private/miller-suite-registry.json"; do
    if [ -n "$SOURCE" ] && [ -f "$SOURCE" ]; then
        cp "$SOURCE" "$OUT" && echo "Embedded the Suite registry" && exit 0
    fi
done
if [ "$ACTION" = "install" ] && [ "$CODE_SIGNING_ALLOWED" != "NO" ]; then
    echo "error: no Suite registry for this archive; set MILLER_SUITE_REGISTRY to its path" >&2
    exit 1
fi
echo "note: no Suite registry; this build knows only Afterglow's own plans"
