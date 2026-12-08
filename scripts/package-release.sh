#!/bin/bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
    printf 'Usage: %s [output-directory]\n' "$0" >&2
    exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
version=0.1.0
output_directory="${1:-$repo_root/.build/release-v$version}"
mkdir -p "$output_directory"
output_directory="$(cd -- "$output_directory" && pwd -P)"
zip_name="Open-Inbox-v$version-macos-universal.zip"

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version >/dev/null 2>&1; then
    for xcode_app in /Applications/Xcode.app /Applications/Xcode-*.app; do
        if [[ -x "$xcode_app/Contents/Developer/usr/bin/xcodebuild" ]]; then
            export DEVELOPER_DIR="$xcode_app/Contents/Developer"
            break
        fi
    done
fi

staging="$(mktemp -d "$output_directory/package.XXXXXX")"
trap 'rm -rf -- "$staging"' EXIT
app_name="Open Inbox.app"
app="$staging/$app_name"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"

build_slice() {
    local architecture="$1"
    local scratch_path="$output_directory/SwiftPM-$architecture"
    local module_cache="$scratch_path/ModuleCache"
    local bin_path
    local build_args=(
        --package-path "$repo_root"
        --scratch-path "$scratch_path"
        --configuration release
        --triple "$architecture-apple-macosx13.0"
        -Xswiftc -gnone
    )
    mkdir -p "$module_cache"
    export CLANG_MODULE_CACHE_PATH="$module_cache"
    export SWIFTPM_MODULECACHE_OVERRIDE="$module_cache"
    printf 'Building %s release slice\n' "$architecture" >&2
    xcrun swift build "${build_args[@]}" >&2
    bin_path="$(xcrun swift build "${build_args[@]}" --show-bin-path)"
    install -m 755 "$bin_path/OpenInbox" "$staging/OpenInbox-$architecture"
    # Drop debug records that can contain absolute paths from the build machine.
    xcrun strip -S "$staging/OpenInbox-$architecture"
    lipo "$staging/OpenInbox-$architecture" -verify_arch "$architecture"
}

build_slice arm64
build_slice x86_64
lipo -create "$staging/OpenInbox-arm64" "$staging/OpenInbox-x86_64" -output "$contents/MacOS/OpenInbox"
lipo "$contents/MacOS/OpenInbox" -verify_arch arm64
lipo "$contents/MacOS/OpenInbox" -verify_arch x86_64
chmod 755 "$contents/MacOS/OpenInbox"

install -m 644 "$repo_root/Assets/OpenInboxIcon.png" "$contents/Resources/OpenInboxIcon.png"
install -m 644 "$repo_root/Assets/OpenInbox.icns" "$contents/Resources/OpenInbox.icns"
install -m 644 "$repo_root/LICENSE" "$contents/Resources/LICENSE.txt"

cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>OpenInbox</string>
    <key>CFBundleIconFile</key><string>OpenInbox.icns</string>
    <key>CFBundleIdentifier</key><string>org.openinbox.app</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>Open Inbox</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict>
</plist>
PLIST

plutil -lint "$contents/Info.plist" >&2
# The bundle is generated locally. Exclude inherited Finder information and resource forks before signing.
xattr -cr "$app"
identity="${OPEN_INBOX_SIGN_IDENTITY:--}"
if [[ "$identity" == "-" ]]; then
    codesign --force --sign - --timestamp=none "$app" >&2
    printf 'Signed ad hoc. The archive is an unnotarized preview.\n' >&2
else
    codesign --force --sign "$identity" --options runtime --timestamp "$app" >&2
    printf 'Signed with the supplied identity. Notarization was not requested.\n' >&2
fi
codesign --verify --strict "$app"

(
    cd -- "$staging"
    export LC_ALL=C TZ=UTC
    # ZIP stores local modification times and entry order. Normalize both for repeatable packaging.
    find "$app_name" -exec touch -t 202612080000 {} +
    find "$app_name" -print | sort | /usr/bin/zip -X -9 -q "$zip_name" -@
    /usr/bin/shasum -a 256 "$zip_name" > "$zip_name.sha256"
    /usr/bin/shasum -a 256 -c "$zip_name.sha256" >&2
)

mkdir -p "$staging/verification"
/usr/bin/ditto -x -k "$staging/$zip_name" "$staging/verification"
codesign --verify --strict "$staging/verification/$app_name"
lipo "$staging/verification/$app_name/Contents/MacOS/OpenInbox" -verify_arch arm64
lipo "$staging/verification/$app_name/Contents/MacOS/OpenInbox" -verify_arch x86_64

mv -f -- "$staging/$zip_name" "$output_directory/$zip_name"
mv -f -- "$staging/$zip_name.sha256" "$output_directory/$zip_name.sha256"
printf '%s\n%s\n' "$output_directory/$zip_name" "$output_directory/$zip_name.sha256"
