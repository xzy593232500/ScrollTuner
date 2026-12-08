#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"

APP=build/ScrollTuner.app
IDENTITY="ScrollTuner Local Signing"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "▶ 编译..."
if [[ "${1:-}" == "--universal" ]]; then
  swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
    Sources/*.swift -o build/ScrollTuner-arm64 \
    -framework Cocoa -framework ServiceManagement -framework ScreenCaptureKit
  swiftc -O -swift-version 5 -target x86_64-apple-macos14.0 \
    Sources/*.swift -o build/ScrollTuner-x86_64 \
    -framework Cocoa -framework ServiceManagement -framework ScreenCaptureKit
  lipo -create -output "$APP/Contents/MacOS/ScrollTuner" build/ScrollTuner-arm64 build/ScrollTuner-x86_64
  rm -f build/ScrollTuner-arm64 build/ScrollTuner-x86_64
else
  ARCH="$(uname -m)"
  swiftc -O -swift-version 5 -target "${ARCH}-apple-macos14.0" \
    Sources/*.swift -o "$APP/Contents/MacOS/ScrollTuner" \
    -framework Cocoa -framework ServiceManagement -framework ScreenCaptureKit
fi

cp Resources/Info.plist "$APP/Contents/Info.plist"

echo "▶ 生成图标..."
swift Tools/make_icon.swift "$APP/Contents/Resources/AppIcon.icns"

echo "▶ 签名..."
# 有固定的本地签名证书就用它（重新编译后系统权限不会失效），否则临时签名
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  codesign --force --deep --sign "$IDENTITY" --identifier com.xujiayi.scrolltuner "$APP"
else
  codesign --force --deep --sign - --identifier com.xujiayi.scrolltuner "$APP"
fi

echo "✅ 完成: $APP"
