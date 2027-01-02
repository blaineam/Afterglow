#!/usr/bin/env bash
# What a test machine lacks: the watch and phone that Tools/test_watch_link.sh looks for by name.
set -euo pipefail
case "$SUITES" in *watch-link*)
  xcrun simctl pair "$(bash ../_shared/ci/pipeline/simulator.sh watchOS com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-11-46mm 'Afterglow Link Watch')" \
    "$(bash ../_shared/ci/pipeline/simulator.sh iOS com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max 'Afterglow Link iPhone')" ;;
esac
