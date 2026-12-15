#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
swift build
(cd cloud && go test ./...)
swiftc -parse-as-library Sources/PersonalAgent/{Meeting,Audio,Playback,Whisper,AWS,Video,Store,Windows}.swift \
  Tests/PersonalAgentTests/*.swift -o .build/checks
.build/checks
