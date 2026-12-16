#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=${1:-"$ROOT/.artifacts/FlashLink.app"}
BIN="$ROOT/.build/release/FlashLinkMacApp"
MOONLIGHT="$ROOT/.artifacts/Moonlight.app"

if [ ! -x "$MOONLIGHT/Contents/MacOS/Moonlight" ] ||
   [ "$ROOT/patches/moonlight-flashlink-lan.patch" -nt "$MOONLIGHT/Contents/MacOS/Moonlight" ] ||
   [ "$ROOT/build-moonlight.sh" -nt "$MOONLIGHT/Contents/MacOS/Moonlight" ]; then
    "$ROOT/build-moonlight.sh"
fi
swift build --package-path "$ROOT" -c release --product FlashLinkMacApp
mkdir -p "$(dirname -- "$OUT")"
STAGING=$(mktemp -d "$(dirname -- "$OUT")/.flashlink-package.XXXXXX")
trap 'rm -rf "$STAGING"' EXIT
BUNDLE="$STAGING/FlashLink.app"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Helpers"
cp "$BIN" "$BUNDLE/Contents/MacOS/FlashLinkMacApp"
cp "$ROOT/Info.plist" "$BUNDLE/Contents/Info.plist"
ditto "$MOONLIGHT" "$BUNDLE/Contents/Helpers/Moonlight.app"
minimum_os=$(/usr/bin/vtool -show-build "$MOONLIGHT/Contents/MacOS/Moonlight" | awk '$1 == "minos" { print $2; exit }')
if [ -n "$minimum_os" ]; then
    /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $minimum_os" "$BUNDLE/Contents/Info.plist"
fi
codesign --force --sign - "$BUNDLE"
codesign --verify --deep --strict "$BUNDLE"
plutil -lint "$BUNDLE/Contents/Info.plist"
if [ -e "$OUT" ]; then
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$OUT/Contents/Info.plist" 2>/dev/null || true)
    [ "$bundle_id" = dev.flashlink.macos-client ] || {
        echo "输出路径已存在，请指定新的 FlashLink.app 路径。" >&2
        exit 1
    }
    mv "$OUT" "$STAGING/Previous.app"
fi
if ! mv "$BUNDLE" "$OUT"; then
    [ ! -e "$STAGING/Previous.app" ] || mv "$STAGING/Previous.app" "$OUT"
    exit 1
fi
printf 'Created %s\n' "$OUT"
