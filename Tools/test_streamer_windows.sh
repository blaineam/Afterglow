#!/bin/zsh
# Tries Afterglow Streamer on a Windows computer over SSH and says what works, with no phone:
#   zsh Tools/test_streamer_windows.sh USER@HOST [options of afterglow-check]
#   AFTERGLOW_WINDOWS=USER@HOST zsh Tools/test_streamer_windows.sh --card --pads
# The programs come from AFTERGLOW_STREAMER, a folder with the unpacked artifact
# afterglow-streamer-Windows, or else from the newest CI run that kept one (needs gh).
# The results, for a program, are left in ${TMPDIR}/afterglow/streamer-windows.json.
# Exit code 0: everything asked for works. 1: something doesn't. 2: it couldn't be tried.
set -u
P=${0:A:h:h}
WHO=${AFTERGLOW_WINDOWS:-}
[[ ${1:-} == *@* ]] && { WHO=$1; shift; }
untried() { echo "Couldn't be tried: $1"; exit 2; }
[ -n "$WHO" ] || untried "no Windows computer named; give USER@HOST or set AFTERGLOW_WINDOWS"
for o in "$@"; do [[ $o =~ '^[A-Za-z0-9:,./-]+$' ]] || untried "'$o' isn't an option of afterglow-check"; done
OUT=${TMPDIR:-/tmp}/afterglow
mkdir -p $OUT
rm -f $OUT/streamer-windows.json

FROM=${AFTERGLOW_STREAMER:-}
if [ -z "$FROM" ]; then
    FROM=$OUT/streamer-windows
    rm -rf ${FROM:?}
    REPO=blaineam/Afterglow
    RUN=$(gh api "repos/$REPO/actions/artifacts?name=afterglow-streamer-Windows&per_page=1" --jq '.artifacts[] | select(.expired | not) | .workflow_run.id') || untried "gh can't list the CI runs"
    [ -n "$RUN" ] || untried "no CI run has kept the program; start one by hand (Actions, CI, Run workflow)"
    gh run download $RUN --repo $REPO --name afterglow-streamer-Windows --dir $FROM || untried "the program can't be downloaded"
    echo "The program is from CI run $RUN"
fi
for f in afterglow-check.exe afterglow-streamer.exe; do [ -f $FROM/$f ] || untried "$FROM/$f isn't there"; done

SSH=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15)
REMOTE=afterglow-check
ssh $SSH $WHO "powershell -NoProfile -Command \"New-Item -ItemType Directory -Force $REMOTE | Out-Null\"" || untried "$WHO doesn't answer over SSH"
scp -q $SSH $FROM/afterglow-check.exe $FROM/afterglow-streamer.exe $P/Tools/test_streamer_windows.ps1 "$WHO:$REMOTE/" || untried "the program can't be copied to $WHO"
ssh $SSH $WHO "powershell -NoProfile -ExecutionPolicy Bypass -File $REMOTE/test_streamer_windows.ps1 -Json $REMOTE/result.json $*"
STATUS=$?
scp -q $SSH "$WHO:$REMOTE/result.json" $OUT/streamer-windows.json 2>/dev/null && echo "Results: $OUT/streamer-windows.json"
ssh $SSH $WHO "powershell -NoProfile -Command \"Remove-Item -Recurse -Force $REMOTE\"" 2>/dev/null
# SSH's own trouble is not a verdict on the streamer.
[ $STATUS -le 2 ] || untried "the connection to $WHO broke (ssh ended with $STATUS)"
exit $STATUS
