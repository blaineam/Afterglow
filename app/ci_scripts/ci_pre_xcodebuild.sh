#!/bin/zsh
# Xcode Cloud, before the build. Custom environment variables reach these scripts but not Xcode's
# build phases, so the tempo catalogue's key goes to a file that Tools/embed_tempo_key.sh reads.
# Set it in the workflow's Environment as AUDIOMETA_API_KEY, marked secret.
set -euo pipefail
cd "$CI_PRIMARY_REPOSITORY_PATH/app"
# The Suite's private registry, for Tools/embed_suite_registry.sh: the whole JSON in
# MILLER_SUITE_REGISTRY_JSON, marked secret.
if [ -n "${MILLER_SUITE_REGISTRY_JSON:-}" ]; then
    print -rn -- "$MILLER_SUITE_REGISTRY_JSON" > .suite-registry.json
    echo "The Suite registry is ready for the build"
elif [ "${CI_XCODEBUILD_ACTION:-}" = "archive" ]; then
    # Without it, people who bought Player Won or Miller Ultimate in another app would meet the locks.
    echo "error: MILLER_SUITE_REGISTRY_JSON is not set in this Xcode Cloud workflow" >&2
    exit 1
fi
if [ -n "${AUDIOMETA_API_KEY:-}" ]; then
    print -rn -- "$AUDIOMETA_API_KEY" > .audiometa-key
    echo "The tempo catalogue key is ready for the build"
elif [ "${CI_XCODEBUILD_ACTION:-}" = "archive" ]; then
    # A release without it would quietly lose online tempos.
    echo "error: AUDIOMETA_API_KEY is not set in this Xcode Cloud workflow" >&2
    exit 1
fi
