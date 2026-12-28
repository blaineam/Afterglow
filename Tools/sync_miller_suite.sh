#!/bin/zsh
# Copies the shared purchase code (MillerSuite, public in the Ark repository) into the app, library
# only. The copy is committed, so the app builds from this repository alone.
#   Tools/sync_miller_suite.sh <path to an Ark checkout>
set -euo pipefail
[[ $# -eq 1 && -d "$1/MillerSuite/Sources/MillerSuite" ]] || { echo "usage: $0 <path to an Ark checkout>" >&2; exit 2 }
here=${0:A:h:h}/app/Packages/MillerSuite
rsync -a --delete "$1/MillerSuite/Sources/" "$here/Sources/"
echo "Copied from Ark $(git -C "$1" rev-parse --short HEAD). Look over the difference, and note the commit in $here/README.md:"
git -C "$here" status --short .
