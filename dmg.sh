#!/bin/zsh
# Builds build/Chinwag.dmg: the installer window with the app, an arrow and an Applications
# shortcut. The app inside carries everything except the speech model (downloaded on first run):
#   Contents/Helpers/whisper-server      whisper.cpp, built from source, no Homebrew needed
#   Contents/Helpers/parakeet-cli        the second engine (Parakeet), same source; its model downloads when turned on
#   Contents/Resources/speakers/         sherpa-onnx tool, library and both speaker models
# Usage: ./dmg.sh [--notarize]   (needs cmake and create-dmg: brew install cmake create-dmg)
set -e
cd "$(dirname "$0")"
NOTARIZE=0; [ "$1" = "--notarize" ] && NOTARIZE=1
WHISPER=v1.9.6
SHERPA=2.0.3
CACHE=.cache
mkdir -p $CACHE
command -v cmake >/dev/null || { echo "Install cmake: brew install cmake"; exit 1; }
command -v create-dmg >/dev/null || { echo "Install create-dmg: brew install create-dmg"; exit 1; }

# 1. Speech engine: one binary, Metal shaders built in, only macOS libraries.
if [ ! -x $CACHE/whisper-server-$WHISPER ] || [ ! -x $CACHE/parakeet-cli-$WHISPER ]; then
  rm -rf $CACHE/whisper.cpp
  git clone -q --depth 1 --branch $WHISPER https://github.com/ggml-org/whisper.cpp $CACHE/whisper.cpp
  cmake -S $CACHE/whisper.cpp -B $CACHE/whisper.cpp/build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_OPENMP=OFF -DGGML_BLAS=ON \
    -DWHISPER_BUILD_TESTS=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 >/dev/null
  cmake --build $CACHE/whisper.cpp/build -j 8 --target whisper-server parakeet-cli >/dev/null
  cp $CACHE/whisper.cpp/build/bin/whisper-server $CACHE/whisper-server-$WHISPER
  cp $CACHE/whisper.cpp/build/bin/parakeet-cli $CACHE/parakeet-cli-$WHISPER
fi

# 2. Speaker tools, checked against pinned hashes (same files as install.sh).
SPK=$CACHE/speakers-$SHERPA
if [ ! -f $SPK/embedding.onnx ]; then
  TMP=$(mktemp -d)
  get() { curl -L --fail -s -o "$TMP/$1" "$2" && echo "$3  $TMP/$1" | shasum -a 256 -c --quiet; }
  REL=https://github.com/k2-fsa/sherpa-onnx/releases/download
  get s.tar.bz2 $REL/v$SHERPA/sherpa-onnx-v$SHERPA-osx-arm64-shared-no-tts.tar.bz2 611aee84500fbc8a1295c05c15afeefa74380602ddc1a212e8a703cfe76981fd
  get seg.tar.bz2 $REL/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488
  get emb.onnx $REL/speaker-recongition-models/nemo_en_titanet_small.onnx ad4a1802485d8b34c722d2a9d04249662f2ece5d28a7a039063ca22f515a789e
  tar xjf "$TMP/s.tar.bz2" -C "$TMP"; tar xjf "$TMP/seg.tar.bz2" -C "$TMP"
  rm -rf $SPK; mkdir -p $SPK/bin $SPK/lib
  cp "$TMP"/sherpa-onnx-v$SHERPA-osx-arm64-shared-no-tts/bin/sherpa-onnx-offline-speaker-diarization $SPK/bin/
  cp "$TMP"/sherpa-onnx-v$SHERPA-osx-arm64-shared-no-tts/lib/{libonnxruntime.dylib,libsherpa-onnx-c-api.dylib} $SPK/lib/
  cp "$TMP"/sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx $SPK/segmentation.onnx
  cp "$TMP/emb.onnx" $SPK/embedding.onnx
  rm -rf "$TMP"
fi

# 3. The app, with both inside.
./build.sh --no-install
APP=build/Chinwag.app
mkdir -p $APP/Contents/Helpers
cp $CACHE/whisper-server-$WHISPER $APP/Contents/Helpers/whisper-server
cp $CACHE/parakeet-cli-$WHISPER $APP/Contents/Helpers/parakeet-cli
cp -R $SPK $APP/Contents/Resources/speakers

# 4. Sign inside out, with the hardened runtime (needed for notarisation).
IDENTITY=$(security find-identity -v -p codesigning | grep -m1 -o '"Developer ID Application[^"]*"' | tr -d '"' || true)
[ -n "$IDENTITY" ] || { echo "Needs a Developer ID Application certificate in the keychain."; exit 1; }
sign() { codesign --force --options runtime --timestamp --sign "$IDENTITY" "$@"; }
sign $APP/Contents/Resources/speakers/lib/*.dylib
sign $APP/Contents/Resources/speakers/bin/sherpa-onnx-offline-speaker-diarization
sign $APP/Contents/Helpers/whisper-server
sign $APP/Contents/Helpers/parakeet-cli
sign --entitlements Chinwag.entitlements $APP
codesign --verify --strict --deep $APP

# 5. The installer window. Icon positions match the arrow in dmg/background.html.
[ -f dmg/background.tiff ] || dmg/render-bg.sh
DMG=build/Chinwag.dmg
STAGE=build/dmg-stage
rm -rf $STAGE $DMG; mkdir -p $STAGE
ditto $APP $STAGE/Chinwag.app
create-dmg --volname "Chinwag" --volicon $APP/Contents/Resources/AppIcon.icns \
  --background dmg/background.tiff --window-pos 200 160 --window-size 660 420 \
  --icon-size 112 --text-size 13 --icon "Chinwag.app" 180 215 --hide-extension "Chinwag.app" \
  --app-drop-link 480 215 --no-internet-enable $DMG $STAGE >/dev/null
rm -rf $STAGE
codesign --force --timestamp --sign "$IDENTITY" $DMG

# 6. Optional: Apple's check, so it opens on any Mac without a warning.
if [ "$NOTARIZE" = 1 ]; then
  xcrun notarytool submit $DMG --keychain-profile "${NOTARY_PROFILE:-spool}" --wait
  xcrun stapler staple $DMG
  spctl --assess --type open --context context:primary-signature $DMG
fi
echo "Built $(pwd)/$DMG ($(du -h $DMG | cut -f1))"
