#!/usr/bin/env sh
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

moon build --target wasm --release
mkdir -p dist
cp _build/wasm/release/build/cmd/ffi/ffi.wasm dist/loomdb.wasm
python3 scripts/wasm_report.py dist/loomdb.wasm