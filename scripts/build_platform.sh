#!/usr/bin/env sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
"$root/scripts/build_wasm.sh"
"$root/scripts/build_bridge.sh"
python3 "$root/scripts/platform_smoke.py"