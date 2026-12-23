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

VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Resources/Info.plist")}"
BUILD_DIR="$ROOT_DIR/build/release"
APP_BUNDLE="$BUILD_DIR/QuietBar.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
ZIP_PATH="$BUILD_DIR/QuietBar-${VERSION}-universal.zip"
DMG_PATH="$BUILD_DIR/QuietBar-${VERSION}-universal.dmg"

SKIP_NOTARIZE=0
AD_HOC=0
PUBLISH_GH=0
for arg in "$@"; do
    case "$arg" in
        --skip-notarize) SKIP_NOTARIZE=1 ;;
        --ad-hoc) AD_HOC=1; SKIP_NOTARIZE=1 ;;
        --publish) PUBLISH_GH=1 ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: ./release.sh [--ad-hoc] [--skip-notarize] [--publish]" >&2
            exit 1
            ;;
    esac
done

rm -rf "$BUILD_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

build_arch() {
    local arch="$1"
    local target="${arch}-apple-macosx15.0"
    local obj="$BUILD_DIR/SystemBridge-${arch}.o"
    local bin="$BUILD_DIR/QuietBar-${arch}"

    echo "==> Compiling C bridge ($arch)..."
    "$CLANG" \
        -isysroot "$SDK_PATH" \
        -arch "$arch" \
        -mmacosx-version-min=15.0 \
        -O2 \
        -c "$ROOT_DIR/Sources/SystemBridge.c" \
        -o "$obj"

    echo "==> Compiling Swift sources ($arch)..."
    "$SWIFTC" \
        -sdk "$SDK_PATH" \
        -target "$target" \
        -O \
        -parse-as-library \
        -import-objc-header "$ROOT_DIR/Sources/QuietBar-Bridging-Header.h" \
        "$ROOT_DIR/Sources/L10n.swift" \
        "$ROOT_DIR/Sources/PermissionsManager.swift" \
        "$ROOT_DIR/Sources/MenuBarHiderEngine.swift" \
        "$ROOT_DIR/Sources/QuietBarApp.swift" \
        "$obj" \
        -framework AppKit \
        -framework SwiftUI \
        -framework CoreGraphics \
        -framework ServiceManagement \
        -o "$bin"
}

build_arch arm64
build_arch x86_64

echo "==> Creating universal binary (arm64 + x86_64)..."
lipo -create "$BUILD_DIR/QuietBar-arm64" "$BUILD_DIR/QuietBar-x86_64" -output "$MACOS_DIR/QuietBar"
lipo -info "$MACOS_DIR/QuietBar"

cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS/Info.plist"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
for lproj in "$ROOT_DIR"/Resources/*.lproj; do
    if [[ -d "$lproj" ]]; then
        cp -R "$lproj" "$RESOURCES_DIR/"
    fi
done

SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [[ "$AD_HOC" -eq 1 ]]; then
    SIGN_IDENTITY="-"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application:/ {print $2; exit}' || true)"
fi
if [[ -z "$SIGN_IDENTITY" && "$SKIP_NOTARIZE" -eq 1 ]]; then
    SIGN_IDENTITY="-"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "ERROR: No 'Developer ID Application' certificate found in keychain." >&2
    echo "Create one in Xcode -> Settings -> Accounts -> Manage Certificates -> + -> Developer ID Application, or pass --ad-hoc." >&2
    exit 1
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "==> Signing QuietBar.app (ad-hoc)..."
    codesign --force --deep --sign - "$APP_BUNDLE"
else
    echo "==> Signing QuietBar.app (Hardened Runtime) with: $SIGN_IDENTITY"
    codesign \
        --force \
        --deep \
        --options runtime \
        --timestamp \
        --sign "$SIGN_IDENTITY" \
        "$APP_BUNDLE"
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
    NOTARY_PROFILE="${NOTARY_PROFILE:-quietbar-notary}"
    echo "==> Packaging for Apple notarization..."
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

    echo "==> Submitting to Apple notarization (profile: $NOTARY_PROFILE)..."
    xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

    echo "==> Stapling notarization ticket..."
    xcrun stapler staple "$APP_BUNDLE"
    xcrun stapler validate "$APP_BUNDLE"
    spctl --assess --type execute -vv "$APP_BUNDLE"

    echo "==> Re-packaging stapled zip..."
    rm -f "$ZIP_PATH"
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"
else
    echo "==> Skipping notarization (--skip-notarize)."
    ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"
fi

echo "==> Building DMG ($DMG_PATH)..."
DMG_STAGING="$BUILD_DIR/dmg-staging"
rm -rf "$DMG_STAGING" "$DMG_PATH"
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create -volname "QuietBar" -srcfolder "$DMG_STAGING" -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$DMG_STAGING"

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG_PATH"
    xcrun stapler validate "$DMG_PATH"
fi

echo "==> Release artifacts ready:"
ls -lh "$ZIP_PATH" "$DMG_PATH"

if [[ "$PUBLISH_GH" -eq 1 ]]; then
    TAG="v${VERSION}"
    DMG_SHA="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
    ZIP_SHA="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
    if [[ "$SIGN_IDENTITY" == "-" ]]; then
        NOTES="$(cat <<EOF
Universal macOS build (Apple Silicon & Intel), ad-hoc signed, with native UI in English, Italian, Spanish, French, and German.

### First-launch note (ad-hoc signed)
Because this build is not notarized with an Apple Developer ID certificate, macOS Gatekeeper will block the first launch after downloading. Drag **QuietBar.app** into \`/Applications\` and run once:

\`\`\`bash
xattr -dr com.apple.quarantine /Applications/QuietBar.app
\`\`\`

Or allow it in **System Settings → Privacy & Security → Open Anyway**.

### SHA-256 Checksums
- \`$(basename "$DMG_PATH")\`: \`${DMG_SHA}\`
- \`$(basename "$ZIP_PATH")\`: \`${ZIP_SHA}\`
EOF
)"
    else
        NOTES="$(cat <<EOF
Universal macOS build (Apple Silicon & Intel), signed and notarized with Apple Hardened Runtime.

### SHA-256 Checksums
- \`$(basename "$DMG_PATH")\`: \`${DMG_SHA}\`
- \`$(basename "$ZIP_PATH")\`: \`${ZIP_SHA}\`
EOF
)"
    fi
    echo "==> Publishing GitHub Release $TAG..."
    gh release create "$TAG" "$DMG_PATH" "$ZIP_PATH" \
        --title "QuietBar ${TAG}" \
        --notes "$NOTES"
fi
