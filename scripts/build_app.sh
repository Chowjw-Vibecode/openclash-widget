#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="OpenClashWidget"
EXT_NAME="OpenClashWidgetExtension"
BUNDLE_ID="io.github.openclashwidget"
EXT_BUNDLE_ID="io.github.openclashwidget.widget"
VERSION="1.2.6"
BUILD_VERSION="6"

BUILD_DIR="/tmp/OpenClashWidgetBuild"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
EXT_BUNDLE="$APP_BUNDLE/Contents/PlugIns/$EXT_NAME.appex"
INSTALL_DEST="/Applications/$APP_NAME.app"
EXT_ENTITLEMENTS="$BUILD_DIR/WidgetExtension.entitlements"
ICON_PATH="$ROOT_DIR/assets/AppIcon.icns"

DO_INSTALL=false
DO_ZIP=false
for arg in "$@"; do
    case "$arg" in
        --install) DO_INSTALL=true ;;
        --zip) DO_ZIP=true ;;
    esac
done

echo "==> Building $APP_NAME & $EXT_NAME (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="$BIN_DIR/$APP_NAME"
EXT_BIN="$BIN_DIR/$EXT_NAME"
TEST_BIN="$BIN_DIR/OpenClashWidgetTests"

if [[ ! -f "$APP_BIN" || ! -f "$EXT_BIN" ]]; then
    echo "Error: compiled binaries not found in $BIN_DIR" >&2
    exit 1
fi

if [[ -x "$TEST_BIN" ]]; then
    echo "==> Running unit tests..."
    "$TEST_BIN"
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources" "$APP_BUNDLE/Contents/PlugIns"
cp "$APP_BIN" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

if [[ -f "$ICON_PATH" ]]; then
    cp "$ICON_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleURLName</key>
            <string>$BUNDLE_ID.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>openclashwidget</string>
            </array>
        </dict>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> Assembling $EXT_BUNDLE..."
mkdir -p "$EXT_BUNDLE/Contents/MacOS" "$EXT_BUNDLE/Contents/Resources"
cp "$EXT_BIN" "$EXT_BUNDLE/Contents/MacOS/$EXT_NAME"
chmod +x "$EXT_BUNDLE/Contents/MacOS/$EXT_NAME"

cat > "$EXT_BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>OpenClash 小组件</string>
    <key>CFBundleExecutable</key>
    <string>$EXT_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$EXT_BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$EXT_NAME</string>
    <key>CFBundlePackageType</key>
    <string>XPC!</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key>
        <string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
EOF

cat > "$EXT_ENTITLEMENTS" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <true/>
    <key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key>
    <array>
        <string>/Library/Application Support/OpenClashWidget/WidgetShared/</string>
    </array>
</dict>
</plist>
EOF

echo "==> Clearing extended attributes and signing (ad-hoc)..."
xattr -cr "$APP_BUNDLE"
codesign --force --sign - --entitlements "$EXT_ENTITLEMENTS" "$EXT_BUNDLE"
codesign --force --sign - "$APP_BUNDLE"

if [[ "$DO_ZIP" == true ]]; then
    mkdir -p "$ROOT_DIR/dist"
    ARCH="$(uname -m)"
    ZIP_PATH="$ROOT_DIR/dist/${APP_NAME}-${VERSION}-macos-${ARCH}.zip"
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"
    shasum -a 256 "$ZIP_PATH" | awk '{print $1}' > "${ZIP_PATH}.sha256"
    echo "==> Release archive created: $ZIP_PATH"
    echo "==> SHA-256 checksum saved: ${ZIP_PATH}.sha256"
fi

if [[ "$DO_INSTALL" == true ]]; then
    echo "==> Installing to $INSTALL_DEST..."
    pkill -x "$APP_NAME" 2>/dev/null || true
    # 清理旧版本可能残留的旧 Bundle ID 扩展注册
    pluginkit -r "$INSTALL_DEST/Contents/PlugIns/$EXT_NAME.appex" 2>/dev/null || true
    rm -rf "$INSTALL_DEST"
    cp -R "$APP_BUNDLE" "$INSTALL_DEST"
    xattr -cr "$INSTALL_DEST"
    echo "==> Registering WidgetKit extension with pluginkit..."
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_DEST" || true
    pluginkit -a "$INSTALL_DEST/Contents/PlugIns/$EXT_NAME.appex" || true
    pluginkit -e use -i "$EXT_BUNDLE_ID" || true
    echo "==> Installed: $INSTALL_DEST"
fi

echo "==> Done: $APP_BUNDLE"
