#!/bin/bash
# Compile the clipboard codec from a chosen revision without linking the app or WebP.
set -euo pipefail
if [[ $# != 2 ]]; then
    echo 'Usage: build-clipboard-profiler.sh SOURCE_CHECKOUT OUTPUT_BINARY' >&2
    exit 2
fi
root=$1
binary=$2
driver_dir=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/macshot-clipboard-build.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
encoder="$root/macshot/Services/ImageEncoder.swift"
{
    echo 'import AppKit'
    echo 'import ImageIO'
    echo 'enum ImageEncoder {'
    sed -n '/^    nonisolated static func encodeWithCGImageDestination(/,/^    }/p; /^    nonisolated static func encodeClipboardPNG(/,/^    }/p' "$encoder"
    echo '}'
} >"$scratch/ImageEncoder.swift"
sources=("$scratch/ImageEncoder.swift")
if [[ -f "$root/macshot/Services/ClipboardPNG.swift" ]]; then
    sources+=("$root/macshot/Services/ClipboardPNG.swift")
fi
xcrun swiftc -O -whole-module-optimization -parse-as-library "${sources[@]}" \
    "$driver_dir/profile-clipboard-png.swift" -o "$binary"
