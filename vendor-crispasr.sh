#!/usr/bin/env bash
# Builds a fully static, self-contained crispasr CLI (Metal shaders embedded)
# and drops it in vendor/bin/. Build-machine only — shipped inside the .app.
set -euo pipefail
cd "$(dirname "$0")"

CRISPASR_COMMIT="${CRISPASR_COMMIT:-328e046a018610c4ac0354b1cc0d6fe2a9694f8e}"
SRC="vendor/CrispASR"
OUT="vendor/bin"

command -v cmake >/dev/null || { echo "cmake required: brew install cmake"; exit 1; }

if [ ! -d "$SRC/.git" ]; then
    mkdir -p "$SRC"
    git -C "$SRC" init -q
    git -C "$SRC" remote add origin https://github.com/CrispStrobe/CrispASR
fi
git -C "$SRC" fetch --depth 1 origin "$CRISPASR_COMMIT" --no-tags
git -C "$SRC" checkout -q --detach FETCH_HEAD
git -C "$SRC" submodule update --init --depth 1 --recursive

# Optional codecs (libmp3lame / libopus for MP3/Opus *output*) are found with a
# bare find_library() and have no OFF switch; Homebrew copies would get linked
# dynamically. Pin the cache entries to NOTFOUND and hide Homebrew prefixes.
# The app only feeds 16 kHz mono WAV, so none of this is needed.
rm -rf "$SRC/build-static"
PKG_CONFIG_PATH="" cmake -S "$SRC" -B "$SRC/build-static" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DCRISPASR_BUILD_TESTS=OFF \
    -DCRISPASR_BUILD_EXAMPLES=ON \
    -DCRISPASR_BUILD_SERVER=OFF \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
    -DCMAKE_IGNORE_PATH="/opt/homebrew/lib;/opt/homebrew/include;/usr/local/lib;/usr/local/include" \
    -DLAME_LIBRARY=LAME_LIBRARY-NOTFOUND \
    -DLAME_INCLUDE_DIR=LAME_INCLUDE_DIR-NOTFOUND \
    -DOPUS_LIBRARY=OPUS_LIBRARY-NOTFOUND \
    -DOPUS_INCLUDE_DIR=OPUS_INCLUDE_DIR-NOTFOUND

cmake --build "$SRC/build-static" --config Release --target crispasr-cli -j"$(sysctl -n hw.ncpu)"

mkdir -p "$OUT"
cp "$SRC/build-static/bin/crispasr" "$OUT/crispasr"

echo "--- linkage (should be system libs only) ---"
otool -L "$OUT/crispasr"
if otool -L "$OUT/crispasr" | grep -qE '/opt/homebrew|/usr/local'; then
    echo "ERROR: $OUT/crispasr links non-system libraries (Homebrew / /usr/local) — not self-contained" >&2
    exit 1
fi

# Voice activity detection for Cohere: without utterance-bounded slices it
# writes text over long pauses and loses words where fixed 30 s windows cut a
# sentence. Silero v6.2, from the ggml-org repository whisper.cpp uses, pinned
# and checked; shipped inside the app so nothing is downloaded at runtime.
VAD_REV="9ffd54a1e1ee413ddf265af9913beaf518d1639b"
VAD_FILE="ggml-silero-v6.2.0.bin"
VAD_SHA="2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"
mkdir -p vendor/models
if [ "$(shasum -a 256 "vendor/models/$VAD_FILE" 2>/dev/null | cut -d' ' -f1)" != "$VAD_SHA" ]; then
    curl -fsSL -o "vendor/models/$VAD_FILE" \
        "https://huggingface.co/ggml-org/whisper-vad/resolve/$VAD_REV/$VAD_FILE"
    [ "$(shasum -a 256 "vendor/models/$VAD_FILE" | cut -d' ' -f1)" = "$VAD_SHA" ] \
        || { echo "ERROR: $VAD_FILE checksum mismatch" >&2; rm -f "vendor/models/$VAD_FILE"; exit 1; }
fi
echo "VAD model: vendor/models/$VAD_FILE"
