#!/usr/bin/env bash
# J10：一键演示入口
#
# 自动清理旧数据 → 跑多 Agent 协作演示 → 跑加密演示 → 显示结果摘要。
#
# 用法：scripts/demo.sh [--skip-clean]
#   --skip-clean: 不清理旧 .loombox_demo 目录

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEMO_DIR="$ROOT/.loombox_demo"
SKIP_CLEAN=false

for arg in "$@"; do
  case "$arg" in
    --skip-clean) SKIP_CLEAN=true ;;
  esac
done

echo "════════════════════════════════════════════════════════════"
echo "  LoomDB 一键演示 (J10)"
echo "════════════════════════════════════════════════════════════"
echo ""

# ── 1. 清理旧数据 ───────────────────────────────────────────
if [ "$SKIP_CLEAN" = false ]; then
  echo "▶ 清理旧演示数据..."
  rm -rf "$DEMO_DIR"
  echo "  ✓ 已清理 .loombox_demo/"
else
  echo "▶ 跳过清理（--skip-clean）"
fi
echo ""

# ── 2. 多 Agent 协作演示 ────────────────────────────────────
echo "────────────────────────────────────────────────────────────"
echo "  场景 1：多 Agent 协作（Planner + Executor）"
echo "────────────────────────────────────────────────────────────"
python3 "$ROOT/scripts/multi_agent_demo.py"
echo ""

# ── 3. 加密演示 ────────────────────────────────────────────
echo "────────────────────────────────────────────────────────────"
echo "  场景 2：加密多 Agent 协作"
echo "────────────────────────────────────────────────────────────"
python3 "$ROOT/scripts/multi_agent_encrypted_demo.py"
echo ""

# ── 4. 结果摘要 ─────────────────────────────────────────────
echo "════════════════════════════════════════════════════════════"
echo "  演示完成"
echo "════════════════════════════════════════════════════════════"
echo ""
echo "  盒数据位置：$DEMO_DIR"
echo "  查看事件文件：find $DEMO_DIR -name '*.jsonl' | head -5"
echo "  清理演示数据：rm -rf $DEMO_DIR"
echo ""
echo "  下一步："
echo "    - 运行测试：moon test -p loomdb"
echo "    - 查看文档：docs/index.md"
echo "    - MCP 工具：platform/mcp/server.mjs"
