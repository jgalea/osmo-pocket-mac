#!/bin/sh
set -eu

cd "$(dirname "$0")/.."

swift build -c release --product PocketBar
bin="$(swift build -c release --product PocketBar --show-bin-path)"

app=".build/Pocket Bar.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin/PocketBar" "$app/Contents/MacOS/PocketBar"
cp Support/PocketBar-Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"

echo "$app"
