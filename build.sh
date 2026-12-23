#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
CLT_BIN="/Library/Developer/CommandLineTools/usr/bin"
SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"

if [[ ! -d "$SDK_PATH" ]]; then
    SDK_PATH="$(xcrun --show-sdk-path)"
fi

SWIFTC="$CLT_BIN/swiftc"
CLANG="$CLT_BIN/clang"

if [[ ! -x "$SWIFTC" ]]; then
    SWIFTC="$(xcrun --find swiftc)"
fi
if [[ ! -x "$CLANG" ]]; then
    CLANG="$(xcrun --find clang)"
fi

BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/QuietBar.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"

rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> Compiling C bridge..."
"$CLANG" \
    -isysroot "$SDK_PATH" \
    -arch arm64 \
    -mmacosx-version-min=15.0 \
    -O2 \
    -c "$ROOT_DIR/Sources/SystemBridge.c" \
    -o "$BUILD_DIR/SystemBridge.o"

echo "==> Compiling Swift sources..."
"$SWIFTC" \
    -sdk "$SDK_PATH" \
    -target arm64-apple-macosx15.0 \
    -O \
    -parse-as-library \
    -import-objc-header "$ROOT_DIR/Sources/QuietBar-Bridging-Header.h" \
    "$ROOT_DIR/Sources/L10n.swift" \
    "$ROOT_DIR/Sources/PermissionsManager.swift" \
    "$ROOT_DIR/Sources/MenuBarHiderEngine.swift" \
    "$ROOT_DIR/Sources/QuietBarApp.swift" \
    "$BUILD_DIR/SystemBridge.o" \
    -framework AppKit \
    -framework SwiftUI \
    -framework CoreGraphics \
    -framework ServiceManagement \
    -o "$MACOS_DIR/QuietBar"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS/Info.plist"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
for lproj in "$ROOT_DIR"/Resources/*.lproj; do
    if [[ -d "$lproj" ]]; then
        cp -R "$lproj" "$RESOURCES_DIR/"
    fi
done

# Prefer user's Apple Development cert if available; fall back to ad-hoc.
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/ {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="-"
fi

echo "==> Signing QuietBar.app with: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

echo "==> Built: $APP_BUNDLE"

if [[ "${1:-}" == "--install" ]]; then
    echo "==> Installing to /Applications/QuietBar.app..."
    rm -rf /Applications/QuietBar.app
    cp -R "$APP_BUNDLE" /Applications/QuietBar.app
    echo "==> Installed: /Applications/QuietBar.app"
fi
