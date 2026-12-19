#!/bin/zsh
# The app side of the pose-source seam (app/Packages/AfterglowPoseSeam): source choice, the
# head-prediction and floor rules lifted out of the app with their characterization tests, IMU
# pairing, the bridge to the tracker core driven from a simulated trace, and the phone trace
# writer read back by the simulator's reader. Plain `swift test` on the host, warnings are
# errors, no Simulator.
#   zsh Tools/test_pose_seam.sh
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_SEAM_BUILD:-$HOME/Library/Developer/Afterglow/seam-build}
cd "$P/app/Packages/AfterglowPoseSeam" || exit 1
swift test -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" || exit 1
