#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
cp shared/catalog.sql .build/
swift build
(cd cloud && go test ./...)
if [[ -x .build/speech/agent-speech && -f .build/ggml-tiny.bin ]]; then
  say -v Alex -o .build/test-speech.aiff 'Good morning everyone. The meeting will start at ten tomorrow.'
  afconvert -f WAVE -d LEI16@16000 -c 1 .build/test-speech.aiff .build/test-speech.wav
  if [[ " $* " == *" --hour "* ]]; then
    say -v Alex -o .build/test-system.aiff 'The budget for the project is ready for review.'
    afconvert -f WAVE -d LEI16@16000 -c 1 .build/test-system.aiff .build/test-system.wav
  fi
fi
swiftc -j 4 -target "$(uname -m)-apple-macosx15.0" -parse-as-library Sources/PersonalAgent/{Meeting,MediaStorage,Recall,CalendarLink,Reports,Catalog,Audio,MP3,Playback,Whisper,TextProvider,AWS,Video,Store,Windows}.swift \
  Tests/PersonalAgentTests/*.swift -o .build/checks
LAME="$(command -v lame)" .build/checks "$@"
