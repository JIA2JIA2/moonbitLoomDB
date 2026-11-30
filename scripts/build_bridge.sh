#!/usr/bin/env sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
moon build cmd/bridge --target native --release
mkdir -p dist
cp _build/native/release/build/cmd/bridge/bridge.exe dist/loombox-bridge
echo "built dist/loombox-bridge"