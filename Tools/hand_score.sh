#!/bin/zsh
# The synthetic hand scorer (docs/plans/hand-tracking.md, M1): seeded scenes through the real solver,
# metrics, and a baseline of today's behaviour. No Simulator, no device.
#   zsh Tools/hand_score.sh            # print the table
#   zsh Tools/hand_score.sh check      # exit 1 if a gated metric is over 5% worse than the baseline
#   zsh Tools/hand_score.sh baseline   # rewrite the baseline (commit it with the reason)
#   zsh Tools/hand_score.sh list       # the scenarios
# Traces (afterglow-trace/1, hands slice; landmarks only, no pixels):
#   zsh Tools/hand_score.sh stats <trace.jsonl...>                    # fidelity statistics
#   zsh Tools/hand_score.sh replay <trace.jsonl...> [--score]         # replay through the solver (a session's parts in order); --score: pinch latency vs owner labels
#   zsh Tools/hand_score.sh export <scenario> <out.jsonl> [--seed N]  # a sim run as a trace
#   zsh Tools/hand_score.sh fit <real.jsonl...> --against sim         # the M1b sim-vs-real fidelity table (exit 1 if under 6 of 8 agree, or too little data)
#   zsh Tools/hand_score.sh help                                      # every command; an unknown one prints this and exits 2
# Trace file names may be relative to where you run this: they are made absolute before the script changes directory.
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_CORE_BUILD:-$HOME/Library/Developer/Afterglow/core-build}
BASE=$P/app/Packages/AfterglowTrackingCore/Baselines/hands-baseline.json
# Any argument that names an existing file (relative to where this was run) is passed as an absolute path.
ARGS=()
for a in "$@"; do
    if [[ "$a" != /* && "$a" != -* && ( -e "$a" || "$a" == *.jsonl ) ]]; then ARGS+=("${a:A}"); else ARGS+=("$a"); fi
done
cd "$P/app/Packages/AfterglowTrackingCore" || exit 1
case "${1:-run}" in
    check) swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" handeval check "$BASE" ;;
    baseline) swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" handeval baseline "$BASE" ;;
    *) swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" handeval "${ARGS[@]}" ;;
esac
