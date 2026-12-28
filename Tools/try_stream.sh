#!/bin/zsh
# The Computer window end to end, in the Simulator: builds the streamer with its test picture and
# the app, pairs them, and keeps pictures of what the viewer shows and the app's [Stream] log lines.
#   zsh Tools/try_stream.sh [folder for the pictures]
set -u
P=${0:A:h:h}
OUT=${1:-${TMPDIR:-/tmp}/afterglow/stream}
LOGS=${TMPDIR:-/tmp}/afterglow
mkdir -p $OUT
(cd $P/streamer && cargo build --locked --release --features software-encoder --bins) || exit 1
FOLDER=$(mktemp -d)
# The first run only builds and installs, so that the code is still fresh when it is used.
zsh $P/Tools/native_build_and_run.sh --sim --ei hands 0 > $OUT/build.txt 2>&1 || { tail -20 $OUT/build.txt; exit 1; }
# Its input stays open: every line there asks for a new code.
mkfifo $FOLDER/keys && exec 3<>$FOLDER/keys
$P/streamer/target/release/afterglow-streamer --pattern --text --view-only --port 47931 --folder $FOLDER <&3 > $OUT/streamer.txt 2>&1 &
STREAMER=$!
trap 'kill $STREAMER 2>/dev/null; rm -rf $FOLDER' EXIT
for i in {1..20}; do CODE=$(grep -m1 '^afterglow-pc:' $OUT/streamer.txt) && break; sleep 0.5; done
[ -n "$CODE" ] || { echo "The streamer gave no code"; cat $OUT/streamer.txt; exit 1; }
STEPS="wait 5;press win:home:close;open computer;wait 2;shot computer-list;computer $CODE;wait 8;shot computer-screen;look 0 -24;wait 1.5;shot computer-controls;press hide;look 0 0;wait 8;press win:computer:close;open computer;wait 2;shot computer-known"
zsh $P/Tools/native_build_and_run.sh --sim --ei view 1 --ei hands 0 --ei dump 30 --ei actions "$STEPS" > $OUT/run.txt 2>&1
cp $LOGS/gallery/computer-*.png $OUT/ 2>/dev/null
grep -E "\[Stream\]" $LOGS/native-sim-session.log | cut -c1-200
ls $OUT
grep -q "\[Stream\] Connected" $LOGS/native-sim-session.log
