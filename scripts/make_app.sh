#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CONFIG="${1:-release}"

cd "$MAC_DIR"

swift build -c "$CONFIG" --product NcrustApp

BIN_PATH="$(swift build -c "$CONFIG" --product NcrustApp --show-bin-path)"
APP_DIR="$MAC_DIR/dist/Ncrust.app"
CONTENTS="$APP_DIR/Contents"

rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

cp "$BIN_PATH/NcrustApp" "$CONTENTS/MacOS/Ncrust"
chmod 755 "$CONTENTS/MacOS/Ncrust"
cp "$MAC_DIR/Resources/Info.plist" "$CONTENTS/Info.plist"

RESOURCE_BUNDLE="$(find "$MAC_DIR/.build" -type d -name "*_NcrustApp.bundle" -path "*$(tr '[:lower:]' '[:upper:]' <<< "${CONFIG:0:1}")${CONFIG:1}*" 2>/dev/null | head -1)"
if [ -z "$RESOURCE_BUNDLE" ]; then
    RESOURCE_BUNDLE="$(find "$MAC_DIR/.build" -type d -name "*_NcrustApp.bundle" 2>/dev/null | head -1)"
fi
if [ -n "$RESOURCE_BUNDLE" ] && [ -d "$RESOURCE_BUNDLE" ]; then
    cp -R "$RESOURCE_BUNDLE" "$CONTENTS/Resources/"
else
    echo "error: 未找到 SwiftPM 资源 bundle (*_NcrustApp.bundle)" >&2
    exit 1
fi

if [ -f "$MAC_DIR/Resources/AppIcon.icns" ]; then
    cp "$MAC_DIR/Resources/AppIcon.icns" "$CONTENTS/Resources/AppIcon.icns"
fi

BUNDLE_ID="com.takahashirinta.ncrust.macos"
SIGN_IDENTITY="Ncrust Local Code Signing"

if security find-identity -v -p codesigning | grep -q "$SIGN_IDENTITY"; then
    codesign --force --timestamp=none --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" --deep "$APP_DIR"
    codesign --verify --strict --verbose=2 "$APP_DIR"
else
    echo "warning: 未找到 '$SIGN_IDENTITY' 证书，退回 ad-hoc 签名（重编译后系统权限可能需重新授权）" >&2
    codesign --force --timestamp=none --sign - --identifier "$BUNDLE_ID" --deep "$APP_DIR"
    codesign --verify --strict --verbose=2 "$APP_DIR"
fi

echo "Built: $APP_DIR"
