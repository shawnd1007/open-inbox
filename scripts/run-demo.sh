#!/bin/bash
set -euo pipefail

if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--build-only" ) ]]; then
    printf 'Usage: %s [--build-only]\n' "$0" >&2
    exit 2
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
build_path="$repo_root/.build"
app_path="$build_path/Open Inbox.app"

if [[ -z "${DEVELOPER_DIR:-}" ]] && ! xcodebuild -version >/dev/null 2>&1; then
    for xcode_app in /Applications/Xcode.app /Applications/Xcode-*.app; do
        if [[ -x "$xcode_app/Contents/Developer/usr/bin/xcodebuild" ]]; then
            export DEVELOPER_DIR="$xcode_app/Contents/Developer"
            break
        fi
    done
fi
mkdir -p "$build_path/ModuleCache"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$build_path/ModuleCache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$build_path/ModuleCache}"

swift build --package-path "$repo_root" --scratch-path "$build_path" >&2
bin_path="$(swift build --package-path "$repo_root" --scratch-path "$build_path" --show-bin-path)"
staging_path="$(mktemp -d "$build_path/open-inbox-stage.XXXXXX")"
trap 'rm -rf "$staging_path"' EXIT
staged_app="$staging_path/Open Inbox.app"
contents_path="$staged_app/Contents"
resources_path="$contents_path/Resources"
mkdir -p "$contents_path/MacOS" "$resources_path"
install -m 755 "$bin_path/OpenInbox" "$contents_path/MacOS/OpenInbox"
install -m 644 "$repo_root/Assets/OpenInboxIcon.png" "$resources_path/OpenInboxIcon.png"
install -m 644 "$repo_root/Assets/OpenInbox.icns" "$resources_path/OpenInbox.icns"

cat > "$contents_path/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>OpenInbox</string>
    <key>CFBundleIconFile</key>
    <string>OpenInbox.icns</string>
    <key>CFBundleIdentifier</key>
    <string>org.openinbox.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Open Inbox</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.1</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
</dict>
</plist>
PLIST

codesign --force --sign "${OPEN_INBOX_SIGN_IDENTITY:--}" "$staged_app" >&2

if [[ -e "$app_path" ]]; then
    mv "$app_path" "$staging_path/previous.app"
fi
if ! mv "$staged_app" "$app_path"; then
    if [[ -e "$staging_path/previous.app" ]]; then
        mv "$staging_path/previous.app" "$app_path"
    fi
    exit 1
fi

# Finder can reapply folder metadata when a generated bundle replaces an old one.
if xattr -p com.apple.FinderInfo "$app_path" >/dev/null 2>&1; then
    xattr -d com.apple.FinderInfo "$app_path"
fi

if [[ $# -eq 1 ]]; then
    printf '%s\n' "$app_path"
else
    open "$app_path"
fi
