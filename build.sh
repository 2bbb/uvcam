#!/bin/bash
# Builds build/SuperCam.app (arm64). Requires Xcode (with Metal Toolchain) and `brew install libusb`.
set -euo pipefail
cd "$(dirname "$0")"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
LIBUSB_PREFIX="$(brew --prefix libusb)"
SYPHON_SRC=third_party/Syphon-Framework
SYPHON_PRODUCTS=build/syphon-dd/Build/Products/Release
APP=build/SuperCam.app
MIN_OS=15.0

# 1. Syphon.framework (official Xcode project, unmodified)
if [ ! -f "$SYPHON_SRC/Syphon.xcodeproj/project.pbxproj" ]; then
  git submodule update --init "$SYPHON_SRC"
fi
if [ ! -d "$SYPHON_PRODUCTS/Syphon.framework" ]; then
  xcodebuild -project "$SYPHON_SRC/Syphon.xcodeproj" -scheme Syphon -configuration Release \
    -derivedDataPath build/syphon-dd ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build | grep -E 'error:|\*\* BUILD'
fi

# 2. App executable (libusb linked statically so the app does not need Homebrew at runtime)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources"
xcrun swiftc -O -swift-version 5 -target "arm64-apple-macos$MIN_OS" \
  -module-name SuperCam \
  -import-objc-header app/Bridging.h \
  -I "$LIBUSB_PREFIX/include/libusb-1.0" \
  -F "$SYPHON_PRODUCTS" -framework Syphon \
  "$LIBUSB_PREFIX/lib/libusb-1.0.a" -framework IOKit -framework CoreFoundation -framework Security \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  app/Camera.swift app/main.swift \
  -o "$APP/Contents/MacOS/SuperCam"

# 3. Bundle
ditto "$SYPHON_PRODUCTS/Syphon.framework" "$APP/Contents/Frameworks/Syphon.framework"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>SuperCam</string>
  <key>CFBundleDisplayName</key><string>SuperCam</string>
  <key>CFBundleIdentifier</key><string>local.supercam.SuperCam</string>
  <key>CFBundleExecutable</key><string>SuperCam</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_OS</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST

# 4. Ad-hoc sign (framework first, then app)
codesign --force --sign - "$APP/Contents/Frameworks/Syphon.framework"
codesign --force --sign - "$APP"
echo "built $APP"
