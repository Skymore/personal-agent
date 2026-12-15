#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
if [[ ! -d .build/whisper.cpp ]]; then
  git clone --depth 1 --branch v1.8.2 https://github.com/ggml-org/whisper.cpp .build/whisper.cpp
fi
cmake -S .build/whisper.cpp -B .build/whisper-build -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DGGML_METAL_EMBED_LIBRARY=ON
cmake --build .build/whisper-build --target whisper-cli -j 5
if [[ ! -f .build/ggml-tiny.bin ]]; then
  curl -fLsS --retry 2 https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin \
    -o .build/ggml-tiny.bin.part
  mv .build/ggml-tiny.bin.part .build/ggml-tiny.bin
fi
(cd cloud && go build -trimpath -o ../.build/agent-cloud .)
swift build -c release
app=".build/Personal Agent.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/agent-cloud .build/release/PersonalAgent .build/whisper-build/bin/whisper-cli "$app/Contents/MacOS/"
cp .build/ggml-tiny.bin "$app/Contents/Resources/"
cp .build/whisper.cpp/LICENSE "$app/Contents/Resources/whisper.cpp-LICENSE"
cp scripts/Info.plist "$app/Contents/"
codesign --force -s - "$app/Contents/MacOS/agent-cloud"
codesign --force -s - "$app/Contents/MacOS/whisper-cli"
codesign --force -s - "$app"
codesign --verify --deep --strict "$app"
echo "$app"
