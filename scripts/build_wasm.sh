#!/usr/bin/env sh
set -eu

# 交付主链：Wasm MVP（--target wasm --release）。
# 已知工具链限制（moonc v1.0.0-rc1+3c0520448，2026-11-26 实测）：
#   `moon build --target wasm-gc --release` 在 link-core 阶段崩溃
#   （moonc.ml line 470030 Assertion failed），仅影响 cmd/bridge 的
#   wasm-gc release 链接；cmd/ffi 正常、debug 直链正常、loomdb 包
#   wasm-gc 测试 346/346 全绿——已用「debug 项目产物 + release bundle」
#   复验，ICE 归属工具链 release bundle，与本项目代码无关。
#   升级 moonc（> v1.0.0-rc1）后 wasm-gc release 方可交付；宿主运行时
#   （moonrun）对 wasm-gc 产物亦有 CompileError 兼容问题。
#   wasm-gc bridge 的可用路径：debug 构建（moon build --target wasm-gc，
#   产物 _build/wasm-gc/debug/build/cmd/bridge/bridge.wasm）。
# 本脚本不将 wasm-gc 纳入构建链，避免已知 ICE 阻断交付。

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

moon build --target wasm --release
mkdir -p dist
cp _build/wasm/release/build/cmd/ffi/ffi.wasm dist/loomdb.wasm
python3 scripts/wasm_report.py dist/loomdb.wasm