#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h:h}"
cd "$PROJECT_DIR"
mkdir -p "$PROJECT_DIR/.build/module-cache"
SWIFTPM_MODULECACHE_OVERRIDE="$PROJECT_DIR/.build/module-cache" \
CLANG_MODULE_CACHE_PATH="$PROJECT_DIR/.build/module-cache" \
swift build -c release --disable-sandbox -debug-info-format none

ICONSET_DIR="$PROJECT_DIR/.build/Komo.iconset"
APP_DIR="$PROJECT_DIR/.build/app/Komo.app"
SWIFT_MODULECACHE_PATH="$PROJECT_DIR/.build/module-cache" \
swift -module-cache-path "$PROJECT_DIR/.build/module-cache" \
    Scripts/generate-icon.swift Resources/AppIcon.png "$ICONSET_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
iconutil -c icns "$ICONSET_DIR" -o "$APP_DIR/Contents/Resources/AppIcon.icns"
cp .build/release/Komo "$APP_DIR/Contents/MacOS/Komo"
cp Resources/Info.plist "$APP_DIR/Contents/Info.plist"
cp docs/AGENT_SETUP.md "$APP_DIR/Contents/Resources/AGENT_SETUP.md"
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
echo "$APP_DIR"
