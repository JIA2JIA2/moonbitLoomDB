#!/usr/bin/env sh
set -eu
# MCP Server 协议级回归测试（需要 node：PATH 上没有时回退 ~/.local/node/bin/node）
root=$(cd "$(dirname "$0")/.." && pwd)
node_bin=$(command -v node || echo "$HOME/.local/node/bin/node")
exec "$node_bin" --test "$root/platform/mcp/server_test.mjs"
