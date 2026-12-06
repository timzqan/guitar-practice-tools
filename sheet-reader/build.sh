#!/bin/bash
# 构建「谱」曲谱阅读器（需要 macOS 自带 swiftc，无需 Xcode 工程）
set -e
cd "$(dirname "$0")"
APP="谱.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -parse-as-library main.swift -o "$APP/Contents/MacOS/SheetReader"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "已生成 $APP，可拖到 /Applications"
