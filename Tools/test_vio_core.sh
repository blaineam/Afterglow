#!/bin/zsh
# The tracker core's tests (core/vio): the C++ core through its C ABI, the simulator, the trace
# format, replay and the scorer. Plain `swift test` on the host, warnings are errors, no Simulator.
# Then the regression gates against the committed baselines (release build), one per tracker.
#   zsh Tools/test_vio_core.sh            # tests + gate
#   zsh Tools/test_vio_core.sh --cmake    # also build the core alone with CMake (as Linux and the NDK do)
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_VIO_BUILD:-$HOME/Library/Developer/Afterglow/vio-build}
cd "$P/core/vio" || exit 1
swift test -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" || exit 1
zsh "$P/Tools/vio_score.sh" check || exit 1
# The rotation tracker's sweep: 55 five-minute runs, a few at a time (about 20 s of wall clock).
zsh "$P/Tools/vio_score.sh" check --tracker rotation --jobs 4 || exit 1
# The 6DoF tracker's sweep: 60 one-minute runs (about 15 s of wall clock).
zsh "$P/Tools/vio_score.sh" check --tracker vio --jobs 4 || exit 1
# The image suite: rendered images through the core's front-end into the 6DoF filter, 11 scenarios
# x 3 seeds x 20 to 30 s (about 4 min of wall clock; the renderer is most of it), with absolute
# ceilings on top of the baseline.
zsh "$P/Tools/vio_score.sh" check --tracker vio --images --seeds 1,2,3 --jobs 4 || exit 1
# The same runs fed the simulator's feature tracks: the filter alone, without the front-end.
zsh "$P/Tools/vio_score.sh" check --tracker vio --images --features --seeds 1,2,3 --jobs 4 || exit 1
if [[ "${1:-}" == "--cmake" ]]; then
    cmake -S . -B "$SCRATCH/cmake" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build "$SCRATCH/cmake" || exit 1
fi
