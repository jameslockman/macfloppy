#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 || ( "$1" != "build" && "$1" != "notarized" ) ]]; then
    echo "Usage: export-release.sh {build app|notarized zip}" >&2
    exit 2
fi

kind="$1"
artifact="$2"
if [[ ! -e "$artifact" ]]; then
    echo "Release artifact not found: $artifact" >&2
    exit 1
fi

mkdir -p release
if [[ "$kind" == "build" ]]; then
    destination=$(mktemp -d "release/MacFloppy-build.XXXXXXXX")
    ditto "$artifact" "$destination/$(basename "$artifact")"
else
    destination="release/$(basename "$artifact")"
    if [[ -e "$destination" || -L "$destination" ]]; then
        echo "Refusing to overwrite existing release artifact: $destination" >&2
        exit 1
    fi
    temporary=$(mktemp "release/.MacFloppy-export.XXXXXXXX")
    trap 'rm -f "$temporary"' EXIT
    ditto "$artifact" "$temporary"
    ln "$temporary" "$destination"
fi
printf 'Copied %s output to: %s\n' "$kind" "$destination"
