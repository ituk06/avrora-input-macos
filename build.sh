#!/bin/bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
mkdir -p dist
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
bundle="$build_dir/HTK.app"
mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"

for architecture in arm64 x86_64; do
    swiftc -O -module-cache-path "$build_dir/cache-$architecture" \
        -target "$architecture-apple-macos12.0" main.swift \
        -o "$build_dir/HTK-$architecture"
done

lipo -create "$build_dir/HTK-arm64" "$build_dir/HTK-x86_64" \
    -output "$bundle/Contents/MacOS/HTK"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
"$bundle/Contents/MacOS/HTK" --self-test
ditto -c -k --norsrc --keepParent "$bundle" "$build_dir/HTK-macOS.zip"
mv "$build_dir/HTK-macOS.zip" dist/HTK-macOS.zip
