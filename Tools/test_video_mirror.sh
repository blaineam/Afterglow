#!/bin/zsh
# The browser's video mirror script (app/Afterglow/Browser/web/afterglow-video-mirror.js), on the
# Mac with node's own test runner: its pure logic, and the whole script against a small stand-in
# for a page. No Simulator, no browser, nothing installed. Exit code is node's.
# It cannot say what WebKit puts in a canvas or a snapshot on a phone: docs/VIDEO-CHECK.md.
#   zsh Tools/test_video_mirror.sh
set -u
P=${0:A:h:h}
cd "$P" || exit 1
node --check app/Afterglow/Browser/web/afterglow-video-mirror.js || exit 1
node --test Tools/tests/*.test.js
