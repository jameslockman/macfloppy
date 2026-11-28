#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/sign-app.py --config secrets.json --check

# Match the reference project's native-backend slices, but query their output paths.
BINARIES=(MacFloppyApp macfloppy MacFloppyDeviceHelper)
for ARCH in arm64 x86_64; do
    TRIPLE="${ARCH}-apple-macosx"
    swift build --build-system native --scratch-path ".build/${ARCH}" \
        --configuration release --triple "$TRIPLE"
    BIN_DIR=$(swift build --build-system native --scratch-path ".build/${ARCH}" \
        --configuration release --triple "$TRIPLE" --show-bin-path)
    for BINARY in "${BINARIES[@]}"; do
        test -f "$BIN_DIR/$BINARY"
        mkdir -p ".build/slices/${ARCH}"
        cp "$BIN_DIR/$BINARY" ".build/slices/${ARCH}/$BINARY"
    done
done

APP=".build/release/MacFloppy.app"
rm -rf "$APP/Contents/Extensions/MacFloppyFS.appex"
rm -f "$APP/Contents/Resources/FSKit.md"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for BINARY in "${BINARIES[@]}"; do
    mkdir -p .build/universal
    xcrun lipo -create ".build/slices/arm64/$BINARY" ".build/slices/x86_64/$BINARY" \
        -output ".build/universal/$BINARY"
    ARCHS=$(xcrun lipo -archs ".build/universal/$BINARY")
    case "$ARCHS" in
        "arm64 x86_64"|"x86_64 arm64") ;;
        *) echo "Unexpected architectures in $BINARY: $ARCHS" >&2; exit 1 ;;
    esac
done
cp .build/universal/MacFloppyApp "$APP/Contents/MacOS/MacFloppyApp"
cp .build/universal/macfloppy "$APP/Contents/MacOS/macfloppy"
mkdir -p "$APP/Contents/Library/HelperTools" "$APP/Contents/Library/LaunchDaemons"
cp .build/universal/MacFloppyDeviceHelper "$APP/Contents/Library/HelperTools/MacFloppyDeviceHelper"
cp scripts/com.jameslockman.MacFloppy.device-helper.plist "$APP/Contents/Library/LaunchDaemons/"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp README.md "$APP/Contents/Resources/README.md"

ICON_SOURCE="Images/MacFloppy Icon.png"
ICONSET=".build/MacFloppy.iconset"
mkdir -p "$ICONSET"
for SIZE in 16 32 128 256 512; do
    sips -z "$SIZE" "$SIZE" "$ICON_SOURCE" \
        --out "$ICONSET/icon_${SIZE}x${SIZE}.png" >/dev/null
    DOUBLE_SIZE=$((SIZE * 2))
    sips -z "$DOUBLE_SIZE" "$DOUBLE_SIZE" "$ICON_SOURCE" \
        --out "$ICONSET/icon_${SIZE}x${SIZE}@2x.png" >/dev/null
done
iconutil --convert icns "$ICONSET" --output "$APP/Contents/Resources/MacFloppy.icns"

python3 scripts/sign-app.py --config secrets.json --app "$APP"
printf '\nBuilt Universal 2 app: %s\n' "$APP"
printf 'CLI: %s/Contents/MacOS/macfloppy\n' "$APP"
if [[ "${MACFLOPPY_SKIP_BUILD_EXPORT:-0}" != "1" ]]; then
    bash scripts/export-release.sh build "$APP"
fi