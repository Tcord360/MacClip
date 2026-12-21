#!/bin/bash
# Builds the Clipboard Sync plug-in for MacMod's: build/macmod/ClipboardSync.macmod, a zip of it
# and module.json (what MacMod's update button compares). MacMod's: github.com/Tcord360/MacMods
#
# Clipboard Sync exists only as a MacMod's tool: the core is in the repo root, the adapter in macmod/
set -euo pipefail
cd "$(dirname "$0")/.."

NAME="ClipboardSync"                  # bundle name and title
TOOL_ID="clipboard"                   # MacMod's tool id
MODULE="ClipboardSyncModule"       # Swift module name (unique per plug-in)
PRINCIPAL="MMClipTool"            # Objective-C name of the plug-in class in macmod/
MIN_OS="14.0"
BUILD="${BUILD_NUMBER:-0}"
SOURCES=(ClipCrypto.swift ClipServer.swift ClipSync.swift ClipSettingsView.swift NetInfo.swift macmod/*.swift)
RESOURCES=()

OUT=build/macmod
BUNDLE="$OUT/$NAME.macmod"
rm -rf "$OUT"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources" "$OUT/obj"

# The plug-in contract lives in MacMod's; use the current one.
INTERFACE_URL="${MACMOD_INTERFACE_URL:-https://raw.githubusercontent.com/Tcord360/MacMods/main/Sources/Shared/PluginInterface.swift}"
curl -fsSL "$INTERFACE_URL" -o "$OUT/obj/PluginInterface.swift"
API=$(sed -nE 's/.*static let version = ([0-9]+).*/\1/p' "$OUT/obj/PluginInterface.swift" | head -1)

for ARCH in arm64 x86_64; do
  echo "==> Compiling $NAME plug-in ($ARCH)"
  xcrun -sdk macosx swiftc -O -swift-version 5 \
    -target "$ARCH-apple-macos$MIN_OS" \
    -module-name "$MODULE" -emit-library \
    "${SOURCES[@]}" "$OUT/obj/PluginInterface.swift" \
    -o "$OUT/obj/$MODULE-$ARCH"
done
lipo -create "$OUT/obj/$MODULE-arm64" "$OUT/obj/$MODULE-x86_64" -output "$BUNDLE/Contents/MacOS/$MODULE"

for r in ${RESOURCES[@]+"${RESOURCES[@]}"}; do cp "$r" "$BUNDLE/Contents/Resources/"; done

cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$NAME</string>
    <key>CFBundleIdentifier</key><string>com.tcord360.macmods.$TOOL_ID</string>
    <key>CFBundleExecutable</key><string>$MODULE</string>
    <key>CFBundlePackageType</key><string>BNDL</string>
    <key>CFBundleShortVersionString</key><string>1.0.$BUILD</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>NSPrincipalClass</key><string>$PRINCIPAL</string>
    <key>MacModToolID</key><string>$TOOL_ID</string>
    <key>MacModAPIVersion</key><integer>$API</integer>
</dict>
</plist>
PLIST

codesign --force --sign - "$BUNDLE"
codesign --verify --verbose "$BUNDLE"
(cd "$OUT" && ditto -c -k --keepParent "$NAME.macmod" "$NAME.macmod.zip")
printf '{"id":"%s","name":"%s","version":"1.0.%s","build":%s,"api":%s,"file":"%s.macmod.zip"}\n' \
  "$TOOL_ID" "$NAME" "$BUILD" "$BUILD" "$API" "$NAME" > "$OUT/module.json"
cat "$OUT/module.json"
echo "==> Done: $OUT/$NAME.macmod.zip"
