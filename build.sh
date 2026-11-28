#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="LidAwake"
BUILD_APP="$SCRIPT_DIR/build/${APP_NAME}.app"
INSTALL_APP="/Applications/${APP_NAME}.app"

rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

echo "Compiling $APP_NAME..."
swiftc \
  -O \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework IOKit \
  "$SCRIPT_DIR/LidAwake.swift" \
  "$SCRIPT_DIR/MenuBarSpacing.swift" \
  -o "$BUILD_APP/Contents/MacOS/$APP_NAME"

cp "$SCRIPT_DIR/Info.plist" "$BUILD_APP/Contents/Info.plist"
codesign --force --deep --sign - "$BUILD_APP"

echo "Installing to $INSTALL_APP..."
rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_APP"

echo "Done: $INSTALL_APP"
