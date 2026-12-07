#!/bin/sh
set -eu

cd "$(dirname "$0")"
app=build/ipglance.app
mkdir -p "$app/Contents/MacOS" build/.cache

swiftc -O -warnings-as-errors -target "$(uname -m)-apple-macos13.0" \
    -module-cache-path build/.cache Sources/main.swift -o "$app/Contents/MacOS/ipglance"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>ipglance</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.ipglance</string>
    <key>CFBundleName</key>
    <string>ipglance</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

codesign -s - --force "$app"
ditto -c -k --norsrc --keepParent "$app" build/ipglance.zip
