#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
cp shared/catalog.sql .build/
config=debug
checks=.build/checks
flags=(-j 4)
if [[ "${1:-}" == --release ]]; then
  shift
  config=release
  checks=.build/checks-release
  flags+=(-O -warnings-as-errors)
fi
if [[ "${1:-}" == --realtime ]]; then
  if [[ $# != 2 || ! "${2:-}" =~ ^[1-9][0-9]*$ ]] || (( $2 % 6 != 0 )); then
    echo "Usage: scripts/test.sh [--release] --realtime <seconds, a positive multiple of 6>" >&2
    exit 1
  fi
  if [[ ! -x .build/speech/agent-speech || ! -f .build/ggml-tiny.bin ]]; then
    echo "Run scripts/build.sh before testing local captions" >&2
    exit 1
  fi
fi
swift build -c "$config"
(cd cloud && go test ./...)
if [[ -x .build/speech/agent-speech && -f .build/ggml-tiny.bin ]]; then
  say -v Alex -o .build/test-speech.aiff 'Good morning everyone. The meeting will start at ten tomorrow.'
  afconvert -f WAVE -d LEI16@16000 -c 1 .build/test-speech.aiff .build/test-speech.wav
  if [[ " $* " == *" --hour "* || "${1:-}" == --realtime ]]; then
    say -v Alex -o .build/test-system.aiff 'The budget for the project is ready for review.'
    afconvert -f WAVE -d LEI16@16000 -c 1 .build/test-system.aiff .build/test-system.wav
  fi
fi
swiftc "${flags[@]}" -target "$(uname -m)-apple-macosx15.0" -parse-as-library Sources/PersonalAgent/{Meeting,MediaStorage,Recall,CalendarLink,Reports,Catalog,Audio,MP3,Playback,Whisper,TextProvider,AWS,Video,Store,Windows}.swift \
  Tests/PersonalAgentTests/*.swift -o "$checks"
LAME="$(command -v lame)" "$checks" "$@"
