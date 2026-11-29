#!/bin/bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
mkdir -p dist
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
payload="$build_dir/payload"
bundle="$payload/Avrora Input.app"
mkdir -p "$bundle/Contents/MacOS"
cp -X Info.plist "$bundle/Contents/Info.plist"
for file in Themes/*; do
    [[ -f "$file" ]] || continue
    case "$file" in
        *.[gG][iI][fF]|*.[jJ][pP][gG]|*.[jJ][pP][eE][gG]|*.[pP][nN][gG])
            mkdir -p "$bundle/Contents/Resources/Themes"
            cp -X "$file" "$bundle/Contents/Resources/Themes/"
            ;;
    esac
done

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

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
components="$build_dir/components.plist"
pkgbuild --analyze --root "$payload" "$components"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$components"
pkgbuild --root "$payload" --component-plist "$components" --install-location /Applications \
    --identifier local.htk.macos.pkg --version "$version" "$build_dir/Avrora-Input-macOS.pkg"
mv "$build_dir/Avrora-Input-macOS.pkg" "dist/Avrora-Input-macOS-$version.pkg"
