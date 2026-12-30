#!/bin/bash
# On a CI Mac: the gallery in every listing language, which Tools/capture_store_screenshots.sh then turns into the store's raw
# screenshots. The page in the browser window is Afterglow's own.
set -euo pipefail
cd "$(dirname "$0")/../.."
xcrun metal -v >/dev/null 2>&1 || xcodebuild -downloadComponent MetalToolchain
export SITE_URL="${SITE_URL:-https://wemiller.com/apps/afterglow/}"
# Once to build and install, so the app has the folder the gallery puts its pictures in.
zsh Tools/native_build_and_run.sh --sim --ei dump 3 | tail -20
zsh Tools/capture_gallery.sh
for l in de es fr it ja ko pt-BR zh-Hans; do GALLERY_LANGUAGE=$l zsh Tools/capture_gallery.sh; done
