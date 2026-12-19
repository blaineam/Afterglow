#!/bin/zsh
# The 6DoF tracker's scorer (docs/plans/own-6dof-tracker.md): a seeded visual-inertial simulator
# with a random device per run, deterministic replay through the tracker core, and metrics
# against exact ground truth. No Simulator, no device, no network.
#   zsh Tools/vio_score.sh                 # the table: median (worst) over seeds
#   zsh Tools/vio_score.sh check           # exit 1 if a gated metric is over 5% worse than the baseline
#   zsh Tools/vio_score.sh baseline        # rewrite the baseline (commit it with the reason)
#   zsh Tools/vio_score.sh run --heldout   # seeds the baseline never saw
#   zsh Tools/vio_score.sh run --tracker rotation --runs --jobs 4    # the rotation filter's sweep (5 min x 11 scenarios x 5 seeds)
#   zsh Tools/vio_score.sh check --tracker rotation --jobs 4         # its gate, against its own baseline
#   zsh Tools/vio_score.sh inspect rot_room_seated --tracker rotation --seed 3   # one run over time
#   zsh Tools/vio_score.sh run --tracker vio --runs --jobs 4         # the 6DoF filter's sweep (1 min x 12 scenarios x 5 seeds) and its plan targets
#   zsh Tools/vio_score.sh check --tracker vio --jobs 4              # its gate, against its own baseline
#   zsh Tools/vio_score.sh inspect vio_room_seated --tracker vio --seed 3 [--ideal | --keep td,lens,...]   # one run over time
#   zsh Tools/vio_score.sh run --tracker vio --images --runs --jobs 4           # rendered images through the front-end (7 x 30 s scenarios), front-end table
#   zsh Tools/vio_score.sh run --tracker vio --images --features --runs --jobs 4   # the same runs fed the simulator's feature tracks instead
#   zsh Tools/vio_score.sh check --tracker vio --images --seeds 1,2,3 --jobs 4     # the image gate (its baseline was written with the same seeds)
#   zsh Tools/vio_score.sh render img_room_seated /tmp/f.pgm --seed 2 --frame 200   # one rendered image
#   zsh Tools/vio_score.sh tracks img_room_seated /tmp/t.pgm --seed 2 --frame 200   # the same with the front-end's tracks drawn
#   zsh Tools/vio_score.sh list | devices | help
#   zsh Tools/vio_score.sh export <scenario> <out.jsonl> [--seed N] [--duration S]
#   zsh Tools/vio_score.sh replay <trace.jsonl> [--out poses.jsonl] [--score]
# File names may be relative to where you run this: they are made absolute before the script changes directory.
set -u
P=${0:A:h:h}
SCRATCH=${AFTERGLOW_VIO_BUILD:-$HOME/Library/Developer/Afterglow/vio-build}
BASE=$P/core/vio/Baselines/vio-baseline.json
# Each tracker has its own suite and its own baseline: `--tracker rotation` anywhere in the arguments.
[[ " $* " == *" --tracker rotation "* ]] && BASE=$P/core/vio/Baselines/vio-rotation-baseline.json
[[ " $* " == *" --tracker vio "* ]] && BASE=$P/core/vio/Baselines/vio-6dof-baseline.json
# The image suite (rendered pixels through the core's front-end into the 6DoF filter) has its own.
[[ " $* " == *" --images "* ]] && BASE=$P/core/vio/Baselines/vio-image-baseline.json
[[ " $* " == *" --images "* && " $* " == *" --features "* ]] && BASE=$P/core/vio/Baselines/vio-image-features-baseline.json
ARGS=()
for a in "$@"; do
    if [[ "$a" != /* && "$a" != -* && ( -e "$a" || "$a" == *.jsonl ) ]]; then ARGS+=("${a:A}"); else ARGS+=("$a"); fi
done
cd "$P/core/vio" || exit 1
RUN=(swift run -c release -Xswiftc -warnings-as-errors --scratch-path "$SCRATCH" vioeval)
case "${1:-run}" in
    check) "${RUN[@]}" check "$BASE" "${ARGS[@]:1}" ;;
    baseline) "${RUN[@]}" baseline "$BASE" "${ARGS[@]:1}" ;;
    *) "${RUN[@]}" "${ARGS[@]}" ;;
esac
