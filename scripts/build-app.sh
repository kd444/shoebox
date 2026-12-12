#!/bin/zsh
# Builds "iPhone Importer.app" (and a zip for sharing) from source.
# Needs only the free Command Line Tools:  xcode-select --install
set -euo pipefail
cd "${0:A:h}/.."
VERSION=$(cat VERSION)
APP="build/iPhone Importer.app"

swift build -c release --product iPhoneImporter
swift build -c release --product iphone-import

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/iPhoneImporter "$APP/Contents/MacOS/iPhone Importer"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp .build/release/iphone-import build/iphone-import

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>iPhone Importer</string>
  <key>CFBundleDisplayName</key><string>iPhone Importer</string>
  <key>CFBundleIdentifier</key><string>io.github.iphone-importer</string>
  <key>CFBundleExecutable</key><string>iPhone Importer</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSRemovableVolumesUsageDescription</key><string>iPhone Importer saves your photos and videos to the drive you choose.</string>
  <key>NSNetworkVolumesUsageDescription</key><string>iPhone Importer saves your photos and videos to the network drive you choose.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>iPhone Importer saves your photos and videos to the folder you choose.</string>
  <key>NSDesktopFolderUsageDescription</key><string>iPhone Importer saves your photos and videos to the folder you choose.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>iPhone Importer saves your photos and videos to the folder you choose.</string>
</dict></plist>
PLIST

codesign --force --deep -s - "$APP"
(cd build && rm -f "iPhone-Importer-$VERSION.zip" && ditto -c -k --keepParent "iPhone Importer.app" "iPhone-Importer-$VERSION.zip")
echo "Built $APP and build/iPhone-Importer-$VERSION.zip"
