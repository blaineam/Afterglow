#!/bin/zsh
# The Windows programs for `soren run Afterglow stream-windows`, built by CI from the streamer
# sources checked out here: kept builds are used again, and a missing one is asked for and waited
# on. The sources must be committed, and pushed when CI has not built them yet.
set -eu
cd ${0:A:h:h}
OUT=$HOME/Library/Developer/Afterglow/stream-check
[[ -z "$(git status --porcelain -- streamer)" ]] || { echo "streamer/ has uncommitted changes: commit them first"; exit 1; }
SOURCES=$(git rev-parse HEAD:streamer)
[[ -f $OUT/sources && "$(<$OUT/sources)" == $SOURCES ]] && { echo "already here: $SOURCES"; exit 0; }
# This checkout's own repository: left to itself, gh may pick the one it was forked from.
REPO=${${$(git remote get-url origin)%.git}##*github.com?}
NAME=afterglow-desktop-$SOURCES
run_of() { gh api "repos/$REPO/actions/artifacts?name=$NAME" -q '[.artifacts[] | select(.expired | not)][0].workflow_run.id // empty' }
RUN=$(run_of)
if [[ -z $RUN ]]; then
  BRANCH=$(git branch --show-current)
  git fetch -q origin $BRANCH
  [[ "$(git rev-parse FETCH_HEAD:streamer)" == $SOURCES ]] || { echo "push these streamer sources first"; exit 1; }
  echo "asking CI to build them on $BRANCH"
  gh workflow run ci.yml -R $REPO --ref $BRANCH -f streamer_only=true
  sleep 15
  ID=$(gh run list -R $REPO --workflow ci.yml --branch $BRANCH --event workflow_dispatch -L1 --json databaseId -q '.[0].databaseId')
  # Only the Windows job matters, and the Mac's may queue for a long time: go as soon as it is kept.
  for i in {1..120}; do
    RUN=$(run_of)
    [[ -n $RUN || $(gh run view $ID -R $REPO --json status -q .status) == completed ]] && break
    sleep 30
  done
  RUN=$(run_of)
  [[ -n $RUN ]] || { echo "CI run $ID kept no Windows build"; exit 1; }
fi
rm -rf $OUT
gh run download $RUN -R $REPO -n $NAME -D $OUT
print -r -- $SOURCES > $OUT/sources
