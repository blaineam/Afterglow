#!/bin/zsh
# Unpacks a tracker recording that a person chose to send (the zip made by Settings > Own tracker >
# Recordings > Send) and replays it through the tracker core with `vioeval replay`. The archive
# is untrusted input: it is unpacked by a checking extractor (regular files only, names, size and count limits), it is unpacked into a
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

if [[ -z "$OUT" ]]; then OUT=$(mktemp -d "${TMPDIR:-/tmp}/afterglow-recording.XXXXXX") || exit 3; fi
[[ ! -e "$OUT" || -d "$OUT" && -z "$(ls -A "$OUT")" ]] || { print -u2 "$OUT exists and is not empty"; exit 3; }
mkdir -p "$OUT" || exit 3
# Safe unpack: only regular files and folders under afterglow-recording/, no symlinks or other
# special entries, no "..", absolute, backslash or control characters, a cap on entry count and on
# total uncompressed size (zip bomb), and every resolved path must stay inside the output folder.
/usr/bin/python3 -I - "$ARCHIVE" "$OUT" <<'PY' || { print -u2 "refusing archive: unsafe or unreadable"; exit 3; }
import os, stat, sys, zipfile
MAX_ENTRIES, MAX_TOTAL = 20000, 2 * 1024 ** 3
arc, out = sys.argv[1], os.path.realpath(sys.argv[2])
with zipfile.ZipFile(arc) as z:
    infos = z.infolist()
    if not infos or len(infos) > MAX_ENTRIES:
        sys.exit(1)
    total = 0
    plan = []
    for i in infos:
        n = i.filename
        mode = (i.external_attr >> 16) & 0xFFFF
        if not n.startswith("afterglow-recording/") or ".." in n or "\\" in n or n.startswith("/") \
                or any(ord(c) < 32 or ord(c) == 127 for c in n):
            sys.exit(1)
        if stat.S_IFMT(mode) not in (0, stat.S_IFREG, stat.S_IFDIR):
            sys.exit(1)
        total += i.file_size
        if total > MAX_TOTAL:
            sys.exit(1)
        dest = os.path.realpath(os.path.join(out, n))
        if dest != out and not dest.startswith(out + os.sep):
            sys.exit(1)
        plan.append((i, dest))
    for i, dest in plan:
        if i.is_dir():
            os.makedirs(dest, exist_ok=True)
            continue
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        if os.path.islink(dest) or os.path.exists(dest):
            sys.exit(1)
        written = 0
        with z.open(i) as src, open(dest, "xb") as dst:
            while True:
                chunk = src.read(1 << 20)
                if not chunk:
                    break
                written += len(chunk)
                if written > i.file_size:
                    sys.exit(1)
                dst.write(chunk)
PY
DIR="$OUT/afterglow-recording"
for f in manifest.json trace.jsonl; do [[ -f "$DIR/$f" ]] || { print -u2 "the archive has no $f"; exit 3; }; done

print "Unpacked to $DIR"
IMAGES=$(/usr/bin/plutil -extract imagesIncluded raw -o - "$DIR/manifest.json" 2>/dev/null || print false)
for key in deviceModel osVersion appVersion durationSeconds frames recordedOn stoppedBecause note; do
    v=$(/usr/bin/plutil -extract "$key" raw -o - "$DIR/manifest.json" 2>/dev/null) && { v=${v//[[:cntrl:]]/?}; print -r -- "  $key: ${v[1,200]}"; }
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
