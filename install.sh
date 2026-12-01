#!/bin/zsh
# One-shot installer: whisper.cpp engine + speech model + build Chinwag.app into ~/Applications.
set -e
cd "$(dirname "$0")"
command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh"; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Installing Xcode Command Line Tools — re-run this script when done."; xcode-select --install; exit 1; }
brew list whisper-cpp >/dev/null 2>&1 || brew install whisper-cpp
MODELS="$HOME/Library/Application Support/Chinwag/models"
MODEL="$MODELS/ggml-large-v3-turbo-q5_0.bin"
mkdir -p "$MODELS"
if [ ! -f "$MODEL" ]; then
  echo "Downloading speech model (574 MB)…"
  curl -L --fail -o "$MODEL.part" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin
  mv "$MODEL.part" "$MODEL"
fi
# Speaker tools (sherpa-onnx): tell the people on the other side of a call apart, after the call.
SPK="$HOME/Library/Application Support/Chinwag/speakers"
if [ "$(uname -m)" = arm64 ] && { [ ! -x "$SPK/bin/sherpa-onnx-offline-speaker-diarization" ] || [ ! -f "$SPK/embedding.onnx" ] || [ ! -f "$SPK/lib/libsherpa-onnx-c-api.dylib" ]; }; then
  echo "Downloading speaker tools (about 70 MB)…"
  TMP=$(mktemp -d)
  get() { curl -L --fail -s -o "$TMP/$1" "$2" && echo "$3  $TMP/$1" | shasum -a 256 -c --quiet; }
  REL=https://github.com/k2-fsa/sherpa-onnx/releases/download
  get s.tar.bz2 $REL/v2.0.3/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts.tar.bz2 611aee84500fbc8a1295c05c15afeefa74380602ddc1a212e8a703cfe76981fd
  get seg.tar.bz2 $REL/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 24615ee884c897d9d2ba09bb4d30da6bb1b15e685065962db5b02e76e4996488
  get emb.onnx $REL/speaker-recongition-models/nemo_en_titanet_small.onnx ad4a1802485d8b34c722d2a9d04249662f2ece5d28a7a039063ca22f515a789e
  tar xjf "$TMP/s.tar.bz2" -C "$TMP"; tar xjf "$TMP/seg.tar.bz2" -C "$TMP"
  mkdir -p "$SPK/bin" "$SPK/lib"
  cp "$TMP"/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts/bin/sherpa-onnx-offline-speaker-diarization "$SPK/bin/"
  cp "$TMP"/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts/lib/libonnxruntime*.dylib "$TMP"/sherpa-onnx-v2.0.3-osx-arm64-shared-no-tts/lib/libsherpa-onnx-c-api.dylib "$SPK/lib/"
  cp "$TMP"/sherpa-onnx-pyannote-segmentation-3-0/model.int8.onnx "$SPK/segmentation.onnx"
  cp "$TMP/emb.onnx" "$SPK/embedding.onnx"
  rm -rf "$TMP"
fi
./build.sh
pkill -x Chinwag 2>/dev/null || true
open ~/Applications/Chinwag.app
echo "Done. Grant Microphone + Accessibility when asked (System Settings → Privacy & Security)."
