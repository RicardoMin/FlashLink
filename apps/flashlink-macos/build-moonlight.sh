#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SOURCE="$ROOT/.moonlight/source"
BUILD="$ROOT/.moonlight/build"
OUT="$ROOT/.artifacts/Moonlight.app"
COMMIT=c8b3e89113a08457ca3ec0d17a8dbc822f3d581e

for tool in git curl shasum unzip qmake6 make macdeployqt codesign; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "缺少构建工具：$tool。请先安装 Xcode Command Line Tools 和 Qt 6（brew install qtbase qtdeclarative qtshadertools qtsvg qttools）。" >&2
        exit 1
    }
done

mkdir -p "$(dirname -- "$SOURCE")"
if [ ! -d "$SOURCE/.git" ]; then
    git init "$SOURCE"
    git -C "$SOURCE" remote add origin https://github.com/moonlight-stream/moonlight-qt.git
fi
if ! git -C "$SOURCE" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
    git -C "$SOURCE" -c http.version=HTTP/1.1 fetch --depth 1 origin "$COMMIT"
fi
git -C "$SOURCE" checkout --detach "$COMMIT"
git -C "$SOURCE" submodule update --init --depth 1 --recursive

PATCH="$ROOT/patches/moonlight-flashlink-lan.patch"
if git -C "$SOURCE" apply --check "$PATCH" 2>/dev/null; then
    git -C "$SOURCE" apply "$PATCH"
elif ! git -C "$SOURCE" apply --reverse --check "$PATCH"; then
    echo "Moonlight 固定源码与 FlashLink 补丁不匹配。" >&2
    exit 1
fi
ARCHIVE="$ROOT/.moonlight/macos-universal-v23.zip"
DEPS="$SOURCE/libs/mac"
CHECKSUM=cf11af2aecdd132cecdd00e195d67c90909be21512e2e2727dd8caf83ed436ef
verify_archive() {
    printf '%s  %s\n' "$CHECKSUM" "$1" | shasum -a 256 -c - >/dev/null
}
if [ ! -f "$DEPS/.flashlink-$CHECKSUM" ]; then
    if [ ! -f "$ARCHIVE" ] || ! verify_archive "$ARCHIVE"; then
        curl -fLSs --retry 2 --max-time 120 \
            https://github.com/moonlight-stream/moonlight-qt-deps/releases/download/v23/macos-universal.zip \
            -o "$ARCHIVE.download"
        verify_archive "$ARCHIVE.download"
        mv "$ARCHIVE.download" "$ARCHIVE"
    fi
    rm -rf "$DEPS"
    mkdir -p "$DEPS"
    unzip -q "$ARCHIVE" -d "$DEPS"
    touch "$DEPS/.flashlink-$CHECKSUM"
fi

# Recreate the bundle for deployment while reusing the compiled objects.
rm -rf "$BUILD/app/Moonlight.app"
mkdir -p "$BUILD"
(
    cd "$BUILD"
    qmake6 "$SOURCE/moonlight-qt.pro" QMAKE_APPLE_DEVICE_ARCHS="$(uname -m)"
    make -j"$(sysctl -n hw.logicalcpu)" release
)
PLAYER="$BUILD/app/Moonlight.app"
macdeployqt "$PLAYER" -qmldir="$SOURCE/app/gui" -appstore-compliant -no-codesign
cp "$SOURCE/LICENSE" "$PLAYER/Contents/Resources/Moonlight-Qt-LICENSE.txt"
codesign --force --deep --sign - "$PLAYER"
codesign --verify --deep --strict "$PLAYER"
mkdir -p "$(dirname -- "$OUT")"
rm -rf "$OUT"
ditto "$PLAYER" "$OUT"
printf '%s\n' "$OUT"
