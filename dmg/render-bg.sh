#!/bin/zsh
# Renders background.html to background.tiff (1x + 2x) for the disk image window. Uses Chrome.
set -e
cd "$(dirname "$0")"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
"$CHROME" --headless=new --disable-gpu --hide-scrollbars --window-size=660,420 --force-device-scale-factor=1 --screenshot="$PWD/background.png" "file://$PWD/background.html" 2>/dev/null
"$CHROME" --headless=new --disable-gpu --hide-scrollbars --window-size=660,420 --force-device-scale-factor=2 --screenshot="$PWD/background@2x.png" "file://$PWD/background.html" 2>/dev/null
tiffutil -cathidpicheck background.png background@2x.png -out background.tiff
