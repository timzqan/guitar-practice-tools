#!/bin/bash
# 构建 MiniPlayer（需要 macOS 自带 swiftc）
set -e
cd "$(dirname "$0")"
APP="MiniPlayer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library main.swift -o "$APP/Contents/MacOS/MiniPlayer"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "已生成 $APP，可拖到 /Applications"
