#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swift build
swiftc -parse-as-library Sources/PersonalAgent/{Meeting,Audio,Playback,Whisper}.swift \
  Tests/PersonalAgentTests/*.swift -o .build/checks
.build/checks
