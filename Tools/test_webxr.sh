#!/bin/zsh
# The browser's WebXR layer in a real engine (WebKit unless BROWSER says otherwise), and with
# --catalog every experience in the catalog opened through it (some minutes, and the network).
set -euo pipefail
cd "${0:A:h}/webxr"
[[ -d node_modules/playwright ]] || npm ci
npx playwright install "${BROWSER:-webkit}"
if [[ "${1:-}" == "--catalog" ]]; then
    node check-catalog.mjs ../../app/Afterglow/Plus/webxr-catalog.json catalog-check "${@:2}"
else
    npm test
fi
