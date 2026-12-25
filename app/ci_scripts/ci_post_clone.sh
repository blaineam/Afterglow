#!/bin/zsh
# Xcode Cloud, after the clone. The project is committed, but generating it keeps it true to
# project.yml. Exiting non-zero is the only way to end a run early.
set -euo pipefail
# Stop at once when this version is already on sale (shared guard, pinned). Goes on if it can't be fetched.
if guard=$(curl -fsSL --max-time 20 https://raw.githubusercontent.com/blaineam/ark/269cfb610acf7041a0ebe5f9124fed78f88bf99e/ci/xcc-version-guard.sh); then
  bash -c "$guard" xcc-version-guard "${CI_PRIMARY_REPOSITORY_PATH:-.}" || exit 1
fi

brew install xcodegen
cd "$CI_PRIMARY_REPOSITORY_PATH/app"
xcodegen generate
