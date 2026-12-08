#!/usr/bin/env sh
set -eu

# 交付主链：Wasm MVP（--target wasm --release）。
# 可选 --gc：额外产出 wasm-gc bridge（dist/loombox-bridge-gc.wasm）。
#
# 工具链限制（moonc v1.0.0-rc1+3c0520448，2026-12-08 实测）：
#   1. `moon build --target wasm-gc --release` 在 link-core 优化阶段崩溃
#      （moonc.ml:470030 Assertion failed）。已验证 -O0 可完全绕过
#      （-no-dedup 无效、debug 直链正常、ffi release 正常、loomdb 包
#      wasm-gc 测试全绿）→ --gc 分支用两段式：moon 构建 .core 产物，
#      moonc link-core -O0 手动链接。
#   2. moonrun 对 moonc rc1 的 wasm-gc 产物（debug/-O0 均复现）报
#      CompileError——运行时与编译器版本错配，产物需由支持该格式的
#      宿主（浏览器 / 升级后的 moonrun）执行，本环境无法运行验证。
# 升级 moonc（> v1.0.0-rc1）后可移除两段式与 -O0。

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

moon build --target wasm --release
mkdir -p dist
cp _build/wasm/release/build/cmd/ffi/ffi.wasm dist/loomdb.wasm
python3 scripts/wasm_report.py dist/loomdb.wasm

if [ "${1:-}" = "--gc" ]; then
  # ICE 已知：release 链接优化阶段断言失败，但 .core 产物在链接前已生成。
  # 构建失败时必须校验 core 产物存在，防止静默链接陈旧产物。
  if ! moon build --target wasm-gc --release; then
    core=_build/wasm-gc/release/build/cmd/bridge/bridge.core
    [ -f "$core" ] || { echo "wasm-gc build failed and no bridge.core; abort"; exit 1; }
    echo "warning: wasm-gc release link ICE (known, moonc rc1); linking pre-built core artifacts"
  fi
  bundles=$(find "$HOME/.moon/lib/core/_build/wasm-gc/release/bundle" -name '*.core' | sort)
  moonc link-core $bundles \
    _build/wasm-gc/release/build/loomdb/loomdb.core \
    _build/wasm-gc/release/build/cmd/bridge/bridge.core \
    -main JIA2JIA2/loomdb/cmd/bridge \
    -o dist/loombox-bridge-gc.wasm \
    -pkg-config-path cmd/bridge/moon.pkg \
    -pkg-sources JIA2JIA2/loomdb/loomdb:loomdb \
    -pkg-sources JIA2JIA2/loomdb/cmd/bridge:cmd/bridge \
    -pkg-sources moonbitlang/core:"$HOME/.moon/lib/core" \
    -target wasm-gc -O0
  echo "built dist/loombox-bridge-gc.wasm (wasm-gc release, link -O0)"
fi