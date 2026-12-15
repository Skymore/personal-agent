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
cargo test --manifest-path cloud/Cargo.toml --locked
if [[ -x .build/speech/agent-speech && -f .build/ggml-tiny.bin ]]; then
  # Debug and optimized checks can prepare the same synthetic samples concurrently.
  samples=$(mktemp -d .build/samples.XXXXXX)
  trap 'rm -rf "$samples"' EXIT
  make_sample() {
    say -v Alex -o "$samples/$1.aiff" "$2"
    afconvert -f WAVE -d LEI16@16000 -c 1 "$samples/$1.aiff" "$samples/$1.wav"
    mv "$samples/$1.wav" ".build/$1.wav"
  }
  make_sample test-speech 'Good morning everyone. The meeting will start at ten tomorrow.'
  if [[ " $* " == *" --hour "* || "${1:-}" == --realtime ]]; then
    make_sample test-system 'The budget for the project is ready for review.'
  fi
fi
swiftc "${flags[@]}" -target "$(uname -m)-apple-macosx15.0" -parse-as-library Sources/PersonalAgent/{Interface,Meeting,MediaStorage,Recall,CalendarLink,Reports,Catalog,Audio,MP3,Playback,Whisper,TextProvider,AWS,Video,Store,Windows,TranscriptTable}.swift \
  Tests/PersonalAgentTests/*.swift -o "$checks"
LAME="$(command -v lame)" "$checks" "$@"
