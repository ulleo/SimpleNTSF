#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES_DIR="$SCRIPT_DIR/Sources"
BUILD_DIR="${UMT_BUILD_DIR:-${SIMPLENTFS_BUILD_DIR:-$SCRIPT_DIR/.build}}"
APP_BUNDLE="${UMT_APP_DIR:-${SIMPLENTFS_APP_DIR:-$SCRIPT_DIR/apps/umt.app}}"
SDK="${SDKROOT:-$(xcrun --show-sdk-path)}"
APP_VERSION="$(awk -F '"' '/static let appVersion =/ { print $2 }' "$SOURCES_DIR/Utilities/Constants.swift")"
BUNDLE_ID="$(awk -F '"' '/static let bundleIdentifier =/ { print $2 }' "$SOURCES_DIR/Utilities/Constants.swift")"
agent="$BUNDLE_ID.login.plist"
[[ "$BUNDLE_ID" == "com.ulleo.umt" && "$(plutil -extract Label raw -o - "$SCRIPT_DIR/Resources/$agent")" == "$BUNDLE_ID.login" ]] || exit 1
if [[ ! "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Invalid app version: $APP_VERSION" >&2
    exit 1
fi

mkdir -p "$BUILD_DIR"
STAGING_DIR="$(mktemp -d "$BUILD_DIR/compile.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT

SWIFT_FILES=()
while IFS= read -r source; do SWIFT_FILES+=("$source"); done < <(find "$SOURCES_DIR" -name '*.swift' -type f | LC_ALL=C sort)

echo "🔨 开始编译..."

# Keep UI, editable configuration, login registration and the installer out of the privileged binary.
swiftc -sdk "$SDK" -target arm64-apple-macos12.0 -O -whole-module-optimization \
    "$SCRIPT_DIR/Helper/UMTHelper.swift" \
    "$SOURCES_DIR/Models"/{DiskInfo,DiscoveredVolume,LoginInventory}.swift \
    "$SOURCES_DIR/Utilities"/{Constants,MountPoint}.swift \
    "$SOURCES_DIR/Services"/{CommandRunner,LoginMountPoint,MountPolicy,NTFSDriver,RestrictedOperation,VolumeQuery}.swift \
    -o "$STAGING_DIR/umtHelper"
codesign --force --sign - --identifier "$BUNDLE_ID.helper" --options runtime "$STAGING_DIR/umtHelper"

# Pin the signed helper in the main executable before either file enters the app bundle.
helper_digest="$(/usr/bin/shasum -a 256 < "$STAGING_DIR/umtHelper" | /usr/bin/awk '{print $1}')"
[[ "$helper_digest" =~ ^[0-9a-f]{64}$ ]] || exit 1
printf 'enum BundledHelper { static let sha256 = "%s" }\n' "$helper_digest" > "$STAGING_DIR/BundledHelper.swift"
swiftc -sdk "$SDK" -target arm64-apple-macos12.0 -O "${SWIFT_FILES[@]}" \
    "$STAGING_DIR/BundledHelper.swift" -o "$STAGING_DIR/umt"

# Publish only after a successful compile; never clear an existing build or app directory.
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Helpers" "$APP_BUNDLE/Contents/Resources"
cp "$SCRIPT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
cp "$SCRIPT_DIR/LICENSE" "$APP_BUNDLE/Contents/Resources/LICENSE"
cp "$STAGING_DIR/umtHelper" "$APP_BUNDLE/Contents/Helpers/umtHelper"
cp "$STAGING_DIR/umt" "$BUILD_DIR/umt"
cp "$STAGING_DIR/umt" "$APP_BUNDLE/Contents/MacOS/umt"

cat > "$APP_BUNDLE/Contents/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>umt</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleName</key><string>umt</string>
    <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
    <key>CFBundleVersion</key><string>$APP_VERSION</string>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 ulleo · GPL-3.0-only</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>NSRemovableVolumesUsageDescription</key><string>umt 需要访问可移除宗卷，以核对挂载位置并显示存储空间用量。</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
mkdir -p "$APP_BUNDLE/Contents/Library/LaunchAgents"
rm -f "$APP_BUNDLE/Contents/Library/LaunchAgents/com.local.simplentfs.login.plist"
cp "$SCRIPT_DIR/Resources/$agent" "$APP_BUNDLE/Contents/Library/LaunchAgents/$agent"
# Sign the complete local bundle, including the template for the user's LaunchAgent.
codesign --force --sign - "$APP_BUNDLE"

echo "✅ 编译完成：$APP_BUNDLE"
