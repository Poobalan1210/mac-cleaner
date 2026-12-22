#!/bin/bash
# Builds "dist/Mac Cleaner.app" and runs the checks (on fake folders only).
# Calls swiftc directly so that it works without Xcode or Swift Package Manager.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build dist
FLAGS=(-swift-version 5 -target "$(uname -m)-apple-macos14.0" -module-cache-path .build/cache)

# Some Command Line Tools updates leave an old module map beside its replacement,
# which breaks every Swift build. Hide the old one from this build only.
MAPS="$(xcode-select -p)/usr/include/swift"
if [[ -f "$MAPS/module.modulemap" && -f "$MAPS/bridging.modulemap" ]]; then
  : > .build/empty.modulemap
  cat > .build/overlay.yaml <<YAML
{"version": 0, "roots": [{"type": "file", "name": "$MAPS/module.modulemap",
  "external-contents": "$PWD/.build/empty.modulemap"}]}
YAML
  FLAGS+=(-vfsoverlay .build/overlay.yaml)
fi

# True when the output is missing or older than any of its inputs.
stale() { local out="$1"; shift; [[ ! -e "$out" || -n "$(find "$@" build.sh -newer "$out" -print -quit)" ]]; }

if stale .build/libCleanerCore.a Sources/CleanerCore; then
swiftc "${FLAGS[@]}" -O -wmo -parse-as-library -emit-library -static -emit-module -module-name CleanerCore \
  -emit-module-path .build/CleanerCore.swiftmodule -o .build/libCleanerCore.a Sources/CleanerCore/*.swift
fi

(if stale .build/checks Sources/CoreChecks .build/libCleanerCore.a; then
swiftc "${FLAGS[@]}" -I .build -L .build -lCleanerCore -o .build/checks Sources/CoreChecks/main.swift
fi) &
CHECKS=$!
(if stale .build/MacCleaner Sources/MacCleaner .build/libCleanerCore.a; then
swiftc "${FLAGS[@]}" -O -wmo -parse-as-library -I .build -L .build -lCleanerCore \
  -o .build/MacCleaner Sources/MacCleaner/*.swift
fi) &
APPBUILD=$!
STATUS=0
wait $CHECKS || STATUS=1
wait $APPBUILD || STATUS=1
[[ $STATUS == 0 ]] || exit 1

.build/checks

if stale Icon/AppIcon.icns Icon/draw.swift; then
  swiftc "${FLAGS[@]}" -o .build/draw-icon Icon/draw.swift
  .build/draw-icon .build/AppIcon.iconset
  iconutil -c icns -o Icon/AppIcon.icns .build/AppIcon.iconset
fi

APP="dist/Mac Cleaner.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Icon/AppIcon.icns "$APP/Contents/Resources/"
cp Info.plist "$APP/Contents/Info.plist"
cp .build/MacCleaner "$APP/Contents/MacOS/MacCleaner"
codesign --force --sign - "$APP"
echo "Built $APP"
