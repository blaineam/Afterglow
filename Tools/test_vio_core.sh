#!/bin/zsh
# The tracker core's tests (core/vio): the C++ core through its C ABI, the simulator, the trace
# format, replay and the scorer. Plain `swift test` on the host, warnings are errors, no Simulator.
# Then the regression gate against the committed baseline (release build).
#   zsh Tools/test_vio_core.sh            # tests + gate
#   zsh Tools/test_vio_core.sh --cmake    # also build the core alone with CMake (as Linux and the NDK do)
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_VIO_BUILD:-$HOME/Library/Developer/Afterglow/vio-build}
cd "$P/core/vio" || exit 1
swift test -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" || exit 1
zsh "$P/Tools/vio_score.sh" check || exit 1
if [[ "${1:-}" == "--cmake" ]]; then
    cmake -S . -B "$SCRATCH/cmake" -G Ninja -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build "$SCRATCH/cmake" || exit 1
fi
