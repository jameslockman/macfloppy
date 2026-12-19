#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" == "--help" ]]; then
    cat <<'HELP'
Build, sign, notarize, staple, and package the Universal MacFloppy app.

Requires secrets.json for Developer ID signing. Notarytool credentials must
already be stored in the user's Keychain.

Optional:
  NOTARY_PROFILE   notarytool Keychain profile name (default: MacFloppyNotary)

Output:
  .build/release/MacFloppy-<version>.zip
  release/MacFloppy-<version>.zip
HELP
    exit 0
fi

if [[ $# -ne 0 ]]; then
    echo "Usage: scripts/release-app.sh [--help]" >&2
    exit 2
fi

APP=".build/release/MacFloppy.app"
RELEASE_DIR=".build/release"
NOTARY_PROFILE="${NOTARY_PROFILE:-MacFloppyNotary}"

python3 scripts/sign-app.py --config secrets.json --check
MACFLOPPY_SKIP_BUILD_EXPORT=1 bash scripts/build-app.sh

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
FINAL_ZIP="$RELEASE_DIR/MacFloppy-$VERSION.zip"
DISTRIBUTION_ZIP="release/MacFloppy-$VERSION.zip"
if [[ -e "$DISTRIBUTION_ZIP" || -L "$DISTRIBUTION_ZIP" ]]; then
    echo "Refusing to overwrite existing release artifact: $DISTRIBUTION_ZIP" >&2
    exit 1
fi
if [[ -L "$FINAL_ZIP" || -d "$FINAL_ZIP" ]]; then
    echo "Refusing to replace non-file build artifact: $FINAL_ZIP" >&2
    exit 1
fi

STAGING_DIR=$(mktemp -d "${TMPDIR:-/tmp}/macfloppy-notary.XXXXXX")
SUBMISSION_ZIP="$STAGING_DIR/MacFloppy.app.zip"
NOTARY_RESULT="$STAGING_DIR/notary-result.json"
FINAL_ZIP_TEMP=""
cleanup() {
    rm -f "$SUBMISSION_ZIP" "$NOTARY_RESULT"
    if [[ -n "$FINAL_ZIP_TEMP" ]]; then rm -f "$FINAL_ZIP_TEMP"; fi
    rmdir "$STAGING_DIR"
}
trap cleanup EXIT

ditto -c -k --sequesterRsrc --keepParent "$APP" "$SUBMISSION_ZIP"
echo "Submitting signed MacFloppy app to Apple Notary Service..."
xcrun notarytool submit "$SUBMISSION_ZIP" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait --no-progress --output-format json > "$NOTARY_RESULT"

if ! python3 - "$NOTARY_RESULT" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as result_file:
        result = json.load(result_file)
except (OSError, ValueError):
    print("Could not read the notarization result; the app has not been stapled.", file=sys.stderr)
    raise SystemExit(1)

if result.get("status") != "Accepted":
    print(
        "Notarization was not accepted "
        f"(status: {result.get('status', 'unknown')}; "
        f"id: {result.get('id', 'unavailable')}). "
        "The app has not been stapled.",
        file=sys.stderr,
    )
    raise SystemExit(1)

print(f"Notarization accepted (id: {result.get('id', 'unavailable')}).")
PY
then
    exit 1
fi

echo "Stapling and validating the notarization ticket..."
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

FINAL_ZIP_TEMP=$(mktemp "$RELEASE_DIR/.MacFloppy-final.XXXXXXXX")
ditto -c -k --sequesterRsrc --keepParent "$APP" "$FINAL_ZIP_TEMP"
mv -f "$FINAL_ZIP_TEMP" "$FINAL_ZIP"
FINAL_ZIP_TEMP=""
bash scripts/export-release.sh notarized "$FINAL_ZIP"
echo "Notarized app: $APP"
echo "Distribution ZIP: $FINAL_ZIP"
