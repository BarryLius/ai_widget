#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
bin="$(swift build -c release --show-bin-path)"
stage="$(mktemp -d "$PWD/.build/package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/AIWidget.app"
res="$app/Contents/Resources"
mkdir -p "$res/Collectors"/{ai,traffic} "$app/Contents/MacOS" "$stage/AIWidget.iconset"
cp "$bin/AIWidget" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
cp -R Examples Widgets "$res/"
cp Collectors/storage.py "$res/Collectors/"
for widget in ai traffic; do
    cp "Collectors/$widget/fetch-usage.py" "$res/Collectors/$widget/"
done
cp Collectors/ai/LICENSE "$res/Collectors/ai/"
swift Scripts/icon.swift "$stage/AIWidget.iconset"
iconutil -c icns "$stage/AIWidget.iconset" -o "$res/AIWidget.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
destination="$PWD/.build/AIWidget.app"
if [[ -d "$destination" ]]; then mv "$destination" "$stage/previous.app"; fi
mv "$app" "$destination"
echo "$destination"
