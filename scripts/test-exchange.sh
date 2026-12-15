#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
folder=$(mktemp -d)
trap 'rm -rf "$folder"' EXIT
dotnet run --project windows/Checks -- --exchange "$folder"
scripts/test.sh --exchange "$folder"
dotnet run --no-build --project windows/Checks -- --exchange "$folder"
