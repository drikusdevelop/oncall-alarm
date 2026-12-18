#!/bin/bash
# Builds OnCall Alarm.app.
#   ./build.sh            build only
#   ./build.sh --install  build, copy to /Applications and launch
#   ./build.sh --test     run the tests against a fake database and a fake light switch
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="OnCall Alarm"
# Documents syncs through iCloud, which tags files while they are being signed and makes
# codesign fail now and then. Building in Caches avoids that and keeps Spotlight from
# listing a second copy of the app.
BUNDLE="$HOME/Library/Caches/OnCall Alarm build/$APP_NAME.app"
TARGET="arm64-apple-macos14.0"

if [ "${1:-}" = "--test" ]; then
  mkdir -p build/test
  swiftc -swift-version 5 -target "$TARGET" Sources/Core.swift Sources/Lights.swift Tests/main.swift -o build/core-tests
  ./build/core-tests "$PWD/build/test"
  exit
fi

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
swiftc -swift-version 5 -O -target "$TARGET" \
  Sources/main.swift Sources/Core.swift Sources/Lights.swift Sources/App.swift Sources/Views.swift \
  -o "$BUNDLE/Contents/MacOS/OnCallAlarm"
cp Info.plist "$BUNDLE/Contents/Info.plist"
xattr -cr "$BUNDLE"
codesign --force --sign - "$BUNDLE"
echo "Built $BUNDLE"

if [ "${1:-}" = "--install" ]; then
  DEST="/Applications/$APP_NAME.app"
  # The light switch settings hold its key, so they stay out of the app itself.
  if [ -f lights.json ]; then
    SUPPORT="$HOME/Library/Application Support/$APP_NAME"
    mkdir -p "$SUPPORT"
    install -m 600 lights.json "$SUPPORT/lights.json"
  fi
  pkill -x OnCallAlarm 2>/dev/null && sleep 1 || true
  rm -rf "$DEST"
  # Sign it again where it will actually live.
  ditto --norsrc --noextattr "$BUNDLE" "$DEST"
  codesign --force --sign - "$DEST"
  codesign --verify --strict "$DEST"
  open "$DEST"
  echo "Installed to /Applications/$APP_NAME.app"
fi
