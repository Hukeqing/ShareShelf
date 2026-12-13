#!/usr/bin/env bash
set -euo pipefail

app=${1:?Usage: create-macos-dmg.sh path/to/ShareShelf.app output.dmg}
dmg=${2:?Missing output path}
resources="$app/Contents/Resources"

check_arm64() {
    local binary=$1
    if [[ "$(lipo -archs "$binary")" != arm64 ]]; then
        echo "Expected an arm64-only binary: $binary" >&2
        exit 1
    fi
}

check_arm64 "$app/Contents/MacOS/ShareShelf"
check_arm64 "$app/Contents/Frameworks/AMSMB2.framework/Versions/A/AMSMB2"
plutil -lint "$resources/PrivacyInfo.xcprivacy"

stage=$(mktemp -d "${TMPDIR:-/tmp}/shareshelf-dmg.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/ShareShelf.app"
staged_app="$stage/ShareShelf.app"
for framework in "$staged_app"/Contents/Frameworks/*.framework; do
    codesign --force --sign - --timestamp=none "$framework"
done
codesign --force --sign - --timestamp=none "$staged_app"
codesign --verify --deep --strict "$staged_app"

ln -s /Applications "$stage/Applications"
hdiutil create -volname ShareShelf -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
hdiutil verify "$dmg"

mount_dir=$(mktemp -d "${TMPDIR:-/tmp}/shareshelf-check.XXXXXXXX")
hdiutil attach -readonly -nobrowse -mountpoint "$mount_dir" "$dmg"
result=0
codesign --verify --deep --strict "$mount_dir/ShareShelf.app" || result=$?
hdiutil detach "$mount_dir"
rmdir "$mount_dir" 2>/dev/null || true
exit "$result"
