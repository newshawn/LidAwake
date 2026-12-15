#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="LidAwake"
BUILD_APP="$SCRIPT_DIR/build/${APP_NAME}.app"
TEST_BIN="$SCRIPT_DIR/build/LidAwakeTests"
INSTALL_APP="/Applications/${APP_NAME}.app"
if [[ -n "${LIDAWAKE_SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$LIDAWAKE_SIGN_IDENTITY"
elif security find-identity -p codesigning 2>/dev/null | grep -Fq '"Local Code Signing"'; then
  SIGN_IDENTITY="Local Code Signing"
else
  SIGN_IDENTITY="-"
  echo "Note: 'Local Code Signing' certificate not found; falling back to ad-hoc signing (-)." >&2
fi

MODE="install"
for arg in "$@"; do
  case "$arg" in
    --test) MODE="test" ;;
    --test-tsan) MODE="test-tsan" ;;
    --build-only) MODE="build-only" ;;
    --install) MODE="install" ;;
    *)
      echo "Usage: $0 [--test | --test-tsan | --build-only | --install]" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$SCRIPT_DIR/build"

if [[ "$MODE" == "test" ]]; then
  echo "Compiling unit tests..."
  swiftc \
    -O \
    -target arm64-apple-macos13.0 \
    -framework AppKit \
    -framework ApplicationServices \
    -framework Carbon \
    -framework IOKit \
    "$SCRIPT_DIR/PowerEngine.swift" \
    "$SCRIPT_DIR/VirtualDisplayManager.swift" \
    "$SCRIPT_DIR/SessionController.swift" \
    "$SCRIPT_DIR/MenuBarSpacing.swift" \
    "$SCRIPT_DIR/KeyboardCleaner.swift" \
    "$SCRIPT_DIR/InputSourceGuard.swift" \
    "$SCRIPT_DIR/PowerMonitor.swift" \
    "$SCRIPT_DIR/PowerDashboardView.swift" \
    "$SCRIPT_DIR/IdleAppReaper.swift" \
    "$SCRIPT_DIR/EyeCareBrightness.swift" \
    "$SCRIPT_DIR/AppUninstaller.swift" \
    "$SCRIPT_DIR/AppUninstallerWindow.swift" \
    "$SCRIPT_DIR/Tests/LidAwakeTests.swift" \
    -o "$TEST_BIN"
  echo "Running unit tests..."
  "$TEST_BIN"
  exit 0
fi

if [[ "$MODE" == "test-tsan" ]]; then
  TEST_TSAN_BIN="$SCRIPT_DIR/build/LidAwakeTestsTSan"
  echo "Compiling ThreadSanitizer unit tests..."
  swiftc \
    -Onone -g -sanitize=thread \
    -target arm64-apple-macos13.0 \
    -framework AppKit \
    -framework ApplicationServices \
    -framework Carbon \
    -framework IOKit \
    "$SCRIPT_DIR/PowerEngine.swift" \
    "$SCRIPT_DIR/VirtualDisplayManager.swift" \
    "$SCRIPT_DIR/SessionController.swift" \
    "$SCRIPT_DIR/MenuBarSpacing.swift" \
    "$SCRIPT_DIR/KeyboardCleaner.swift" \
    "$SCRIPT_DIR/InputSourceGuard.swift" \
    "$SCRIPT_DIR/PowerMonitor.swift" \
    "$SCRIPT_DIR/PowerDashboardView.swift" \
    "$SCRIPT_DIR/IdleAppReaper.swift" \
    "$SCRIPT_DIR/EyeCareBrightness.swift" \
    "$SCRIPT_DIR/AppUninstaller.swift" \
    "$SCRIPT_DIR/AppUninstallerWindow.swift" \
    "$SCRIPT_DIR/Tests/LidAwakeTests.swift" \
    -o "$TEST_TSAN_BIN"
  echo "Running ThreadSanitizer unit tests..."
  "$TEST_TSAN_BIN"
  exit 0
fi

rm -rf "$BUILD_APP"
mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources"

echo "Compiling $APP_NAME..."
swiftc \
  -O \
  -target arm64-apple-macos13.0 \
  -framework AppKit \
  -framework ApplicationServices \
  -framework Carbon \
  -framework IOKit \
  "$SCRIPT_DIR/PowerEngine.swift" \
  "$SCRIPT_DIR/VirtualDisplayManager.swift" \
  "$SCRIPT_DIR/SessionController.swift" \
  "$SCRIPT_DIR/MenuBarSpacing.swift" \
  "$SCRIPT_DIR/KeyboardCleaner.swift" \
  "$SCRIPT_DIR/InputSourceGuard.swift" \
  "$SCRIPT_DIR/PowerMonitor.swift" \
  "$SCRIPT_DIR/PowerDashboardView.swift" \
  "$SCRIPT_DIR/IdleAppReaper.swift" \
  "$SCRIPT_DIR/EyeCareBrightness.swift" \
  "$SCRIPT_DIR/AppUninstaller.swift" \
  "$SCRIPT_DIR/AppUninstallerWindow.swift" \
  "$SCRIPT_DIR/LidAwake.swift" \
  -o "$BUILD_APP/Contents/MacOS/$APP_NAME"

cp "$SCRIPT_DIR/Info.plist" "$BUILD_APP/Contents/Info.plist"
echo "Signing $APP_NAME with: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" "$BUILD_APP"
codesign --verify --deep --strict "$BUILD_APP"

if [[ "$MODE" == "build-only" ]]; then
  echo "Built: $BUILD_APP"
  exit 0
fi

echo "Stopping existing $APP_NAME (if running)..."
pkill -x "$APP_NAME" 2>/dev/null || true
for _ in {1..20}; do
  if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

echo "Installing to $INSTALL_APP..."
rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"
rm -rf "$BUILD_APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_APP"

echo "Launching $INSTALL_APP..."
open -a "$INSTALL_APP"
sleep 1
pgrep -fl "$APP_NAME"
echo "Done: $INSTALL_APP"
