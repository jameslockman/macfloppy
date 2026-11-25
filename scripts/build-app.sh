#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/sign-app.py --config secrets.json --check

# Match the reference project's native-backend slices, but query their output paths.
BINARIES=(MacFloppyApp macfloppy MacFloppyFS)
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
EXT="$APP/Contents/Extensions/MacFloppyFS.appex"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$EXT/Contents/MacOS"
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
cp .build/universal/MacFloppyFS "$EXT/Contents/MacOS/MacFloppyFS"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp scripts/FSKit-Info.plist "$EXT/Contents/Info.plist"
cp README.md "$APP/Contents/Resources/README.md"
cp docs/FSKit.md "$APP/Contents/Resources/FSKit.md"

python3 scripts/sign-app.py --config secrets.json --app "$APP"
printf '\nBuilt Universal 2 app: %s\n' "$APP"
printf 'CLI: %s/Contents/MacOS/macfloppy\n' "$APP"