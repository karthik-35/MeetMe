#!/bin/bash
# Build third-party code locally; do not add generated artifacts to Git.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="$ROOT/MeetMe/ThirdParty/whisper"
REV=4979e04f5dcaccb36057e059bbaed8a2f5288315 # whisper.cpp v1.8.2, including its ggml tree
SHA=ec8e33f4c838ed459ad0a23da255c0262f150a6f54839a17e504ddf1495305d5
ARCH="${ARCH:-$(uname -m)}"
case "$ARCH" in arm64|x86_64) ;; *) echo "Unsupported architecture: $ARCH" >&2; exit 1;; esac
[[ "$(uname -s)" == Darwin ]] || { echo "macOS is required." >&2; exit 1; }
for tool in cmake curl shasum tar xcrun; do
    command -v "$tool" >/dev/null || { echo "Missing required tool: $tool" >&2; exit 1; }
done
xcrun --find clang >/dev/null
mkdir -p "$DEST/download" "$DEST/source" "$DEST/lib/$ARCH" "$DEST/generated/include"
ARCHIVE="$DEST/download/$REV.tar.gz"
if [[ ! -f "$ARCHIVE" ]]; then
    curl --fail --location --retry 3 --output "$ARCHIVE.partial" "https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/$REV"
    mv "$ARCHIVE.partial" "$ARCHIVE"
fi
printf '%s  %s\n' "$SHA" "$ARCHIVE" | shasum -a 256 --check
# Re-extract the verified archive each time; never trust an edited source tree.
tar -xzf "$ARCHIVE" -C "$DEST/source"
SOURCE="$DEST/source/whisper.cpp-$REV"
cmake -S "$SOURCE" -B "$DEST/build-$ARCH" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DBUILD_SHARED_LIBS=OFF \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_SERVER=OFF \
    -DWHISPER_CURL=OFF -DWHISPER_COREML=OFF \
    -DGGML_METAL=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF \
    -DGGML_BLAS=ON -DGGML_BLAS_VENDOR=Apple -DGGML_ACCELERATE=ON
cmake --build "$DEST/build-$ARCH" --config Release --parallel "${JOBS:-4}"
for pair in \
    src/libwhisper.a \
    ggml/src/libggml.a \
    ggml/src/libggml-base.a \
    ggml/src/libggml-cpu.a \
    ggml/src/ggml-blas/libggml-blas.a; do
    test -f "$DEST/build-$ARCH/$pair" || { echo "Missing archive: $pair" >&2; exit 1; }
    cp "$DEST/build-$ARCH/$pair" "$DEST/lib/$ARCH/"
done
cp "$SOURCE/include/whisper.h" "$DEST/generated/include/"
cp "$SOURCE"/ggml/include/*.h "$DEST/generated/include/"
cp "$SOURCE/LICENSE" "$DEST/LICENSE"
printf '%s\n' "$REV $ARCH CPU + Apple Accelerate" > "$DEST/BUILD_REVISION"
echo "Prepared whisper.cpp v1.8.2 for $ARCH. Build Xcode for the same architecture."
