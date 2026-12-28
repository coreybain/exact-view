#!/bin/zsh
# Builds "dist/Exact View.app". Signs it if SIGN_ID names an identity in the
# keychain. Without one the app still runs, but macOS forgets its Screen
# Recording permission on every rebuild.
set -euo pipefail
cd "${0:A:h}/.."
app="dist/Exact View.app"
swift build -c release --product ExactView
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/ExactView "$app/Contents/MacOS/Exact View"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleExecutable</key><string>Exact View</string>
	<key>CFBundleIdentifier</key><string>com.coreybaines.exact-view</string>
	<key>CFBundleName</key><string>Exact View</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>15.0</string>
	<key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
codesign --force --options runtime --sign "${SIGN_ID:--}" "$app"
codesign --verify --strict "$app"
echo "$app"
