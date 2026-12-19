#!/bin/zsh
# Unpacks a tracker recording that a person chose to send (the zip made by Settings > Own tracker >
# Recordings > Send) and replays it through the tracker core with `vioeval replay`. The archive
# is untrusted input: its entry names are checked before anything is extracted, it is unpacked into a
# new folder of its own, and nothing in it is executed. No network, no Simulator, no device.
#   zsh Tools/vio_replay_recording.sh <archive.zip> [--out <folder>]
# Without --out the archive is unpacked under a new temporary folder, which is printed. The
# folder holds manifest.json (read it first: it says exactly what is inside), trace.jsonl,
# health.jsonl, trace-cam0/ (only if the person opted into images) and, after the replay,
# poses.jsonl. Replay uses the images when the manifest says there are some.
# Exit codes: 0 replayed, 1 replay differs between two runs, 2 usage, 3 unreadable or unsafe archive.
set -u
P=${0:A:h:h}
if [[ $# -lt 1 || "$1" == -* ]]; then
    print -u2 "usage: zsh Tools/vio_replay_recording.sh <archive.zip> [--out <folder>]"
    exit 2
fi
ARCHIVE=${1:A}
shift
OUT=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --out) [[ $# -ge 2 ]] || { print -u2 "--out needs a folder"; exit 2; }; OUT=${2:A}; shift 2 ;;
        *) print -u2 "unknown argument $1"; exit 2 ;;
    esac
done
[[ -f "$ARCHIVE" ]] || { print -u2 "no such file: $ARCHIVE"; exit 3; }
/usr/bin/unzip -tq "$ARCHIVE" >/dev/null 2>&1 || { print -u2 "not a readable zip archive: $ARCHIVE"; exit 3; }

# Entry names: all under afterglow-recording/, relative, no "..", no backslash, no control characters.
NAMES=("${(@f)$(/usr/bin/unzip -Z1 "$ARCHIVE")}")
(( ${#NAMES} > 0 && ${#NAMES} <= 65535 )) || { print -u2 "unexpected number of entries"; exit 3; }
for n in "${NAMES[@]}"; do
    if [[ "$n" != afterglow-recording/* || "$n" == *..* || "$n" == *\\* || "$n" == /* || "$n" == *[[:cntrl:]]* ]]; then
        print -u2 "refusing archive: unsafe entry name"
        exit 3
    fi
done

if [[ -z "$OUT" ]]; then OUT=$(mktemp -d "${TMPDIR:-/tmp}/afterglow-recording.XXXXXX") || exit 3; fi
[[ ! -e "$OUT" || -d "$OUT" && -z "$(ls -A "$OUT")" ]] || { print -u2 "$OUT exists and is not empty"; exit 3; }
mkdir -p "$OUT" || exit 3
/usr/bin/unzip -q "$ARCHIVE" -d "$OUT" || { print -u2 "could not unpack"; exit 3; }
DIR="$OUT/afterglow-recording"
for f in manifest.json trace.jsonl; do [[ -f "$DIR/$f" ]] || { print -u2 "the archive has no $f"; exit 3; }; done

print "Unpacked to $DIR"
IMAGES=$(/usr/bin/plutil -extract imagesIncluded raw -o - "$DIR/manifest.json" 2>/dev/null || print false)
for key in deviceModel osVersion appVersion durationSeconds frames recordedOn stoppedBecause note; do
    v=$(/usr/bin/plutil -extract "$key" raw -o - "$DIR/manifest.json" 2>/dev/null) && print "  $key: $v"
done
print "  imagesIncluded: $IMAGES"

ARGS=(replay "$DIR/trace.jsonl" --out "$DIR/poses.jsonl")
if [[ "$IMAGES" == "true" ]]; then
    [[ -d "$DIR/trace-cam0" ]] || { print -u2 "the manifest says images are included but trace-cam0 is missing"; exit 3; }
    ARGS+=(--images)
fi
zsh "$P/Tools/vio_score.sh" "${ARGS[@]}"
RC=$?

# The tracker's own health over the recording (counts only; the file is not part of the trace format).
if [[ -f "$DIR/health.jsonl" ]]; then
    /usr/bin/python3 -I - "$DIR/health.jsonl" <<'PY'
import json, sys, collections
c = collections.Counter(); feats = []; shown = collections.Counter()
for line in open(sys.argv[1], encoding="utf-8"):
    try:
        j = json.loads(line)
    except ValueError:
        continue
    c[j.get("health", "?")] += 1
    feats.append(j.get("features", 0))
    shown[j.get("dof", 0)] += 1
n = sum(c.values())
if n:
    print("  tracker health by frame: " + ", ".join(f"{k} {v * 100 // n}%" for k, v in c.most_common()))
    print(f"  features per frame: median {sorted(feats)[n // 2]}, shown pose: " + ", ".join(f"{d}DoF {v * 100 // n}%" for d, v in sorted(shown.items())))
PY
fi
exit $RC
