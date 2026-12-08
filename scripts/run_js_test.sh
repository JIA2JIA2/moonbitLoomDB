#!/usr/bin/env sh
set -eu
# JS 侧运行时回归：wasm ABI、JS SDK（真实 bridge）、IndexedDB 存储层（fake-indexeddb）
# （node 须用 ~/.local/node，PATH 上没有时兜底；MCP 协议回归见 run_mcp_test.sh）
root=$(cd "$(dirname "$0")/.." && pwd)
node_bin=$(command -v node || echo "$HOME/.local/node/bin/node")
exec "$node_bin" --test \
  "$root/bindings/loomdb-wasm_test.mjs" \
  "$root/bindings/loomdb-sdk_test.mjs" \
  "$root/platform/storage/indexeddb_test.mjs"
