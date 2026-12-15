#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
lame="$(brew --prefix lame)"
test -x "$lame/bin/lame" || { echo "Install LAME with brew install lame" >&2; exit 1; }
if [[ ! -d .build/whisper.cpp ]]; then
  git clone --depth 1 --branch v1.8.2 https://github.com/ggml-org/whisper.cpp .build/whisper.cpp
fi
cmake -S speech -B .build/speech -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
cmake --build .build/speech --target agent-speech -j 5
if [[ ! -f .build/ggml-tiny.bin ]]; then
  curl -fLsS --retry 2 https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin \
    -o .build/ggml-tiny.bin.part
  mv .build/ggml-tiny.bin.part .build/ggml-tiny.bin
fi
cargo build --manifest-path cloud/Cargo.toml --locked --release --target-dir cloud/target
swift build -c release
app=".build/Personal Agent.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
rm -f "$app/Contents/MacOS/whisper-cli"
/usr/bin/install -m 755 "$lame/bin/lame" "$app/Contents/MacOS/lame"
cp "$lame/COPYING" "$app/Contents/Resources/LAME-COPYING"
cp "$lame/LICENSE" "$app/Contents/Resources/LAME-LICENSE"
cp cloud/target/release/agent-cloud .build/release/PersonalAgent .build/speech/agent-speech "$app/Contents/MacOS/"
cp shared/catalog.sql .build/ggml-tiny.bin "$app/Contents/Resources/"
cp .build/whisper.cpp/LICENSE "$app/Contents/Resources/whisper.cpp-LICENSE"
cp -R scripts/{en,zh-Hans}.lproj "$app/Contents/Resources/"
cp scripts/Info.plist "$app/Contents/"
codesign --force -s - "$app/Contents/MacOS/lame"
codesign --force -s - "$app/Contents/MacOS/agent-cloud"
codesign --force -s - "$app/Contents/MacOS/agent-speech"
codesign --force -s - "$app"
codesign --verify --deep --strict "$app"
echo "$app"
