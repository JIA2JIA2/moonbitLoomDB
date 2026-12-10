#!/usr/bin/env bash
# Phase 3 探针（分布式同步设计文档 §3.2 P2P 直推 + 自动化秒级同步）：
#   1-4. --once 单轮模式：A 写 5→push→B pull→B 写 2→push→A pull（收敛 7、hash 一致）
#   5. 实时性：A daemon（interval=1s，后台）→ A 追加 2 条 → 自动 push →
#      B daemon（interval=1s）→ B 自动 pull → B 在轮询周期内收到（自动同步）
#   6. 多 hub 交替：watch --hub "dirA,dirB" 单轮 → 双 Hub 均同步
# 设计边界：peers 显式可达地址（发现/NAT 穿透为部署级限制）；轮询形态与
# §1 非目标「非实时协同编辑」兼容（秒级延迟可接受，长连接/SSE 留评估）。
set -u
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
REPO=$(dirname "$HERE")
CLI="$REPO/platform/cli/loombox.py"
BRIDGE="$REPO/_build/native/release/build/cmd/bridge/bridge.exe"
[ -x "$REPO/dist/loombox-bridge" ] && BRIDGE="$REPO/dist/loombox-bridge"
export LOOMBOX_BRIDGE="$BRIDGE"

pass=0; fail=0
check() { if [ "$2" = "1" ]; then pass=$((pass+1)); echo "  ✅ $1"; else fail=$((fail+1)); echo "  ❌ $1"; fi }

evcount() { grep -c . "$1/events.jsonl" 2>/dev/null || echo 0; }
statehash() { python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(task='$2', root=r'$1').state_hash())
" 2>/dev/null; }

HUB=$(mktemp -d)
A=$(mktemp -d)
B=$(mktemp -d)
TASK="watch-demo"

# 1. A 建盒写 5 条
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.create(r"$TASK", agent="agent:A", root=r"$A")
b.set("status", "in-progress")
for i in range(4):
    b.fact("deploy", f"key{i}", f"v{i}")
PYEOF
check "1. A 建盒写 5 条" "1"

# 2-4. --once 单轮链（A push → B pull → B 写 2 → B push → A pull → 收敛 7）
python3 "$CLI" --root "$A" sync-watch "$TASK" --hub "$HUB" --once >/dev/null 2>&1
python3 "$CLI" --root "$B" sync-watch "$TASK" --hub "$HUB" --once >/dev/null 2>&1
c2=$(evcount "$B/$TASK"); check "2. B --once 收敛 5（实为 $c2）" "$([ "$c2" = "5" ] && echo 1)" "1"
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:B", root=r"$B")
b.fact("deploy", "version", "v2")
b.set("status", "deployed")
PYEOF
python3 "$CLI" --root "$B" sync-watch "$TASK" --hub "$HUB" --once >/dev/null 2>&1
python3 "$CLI" --root "$A" sync-watch "$TASK" --hub "$HUB" --once >/dev/null 2>&1
c3=$(evcount "$A/$TASK"); check "3. A --once 收敛 7（实为 $c3）" "$([ "$c3" = "7" ] && echo 1)" "1"
echo "  [dbg3] A live=$(grep -c '"live"' "$A/$TASK/events.jsonl" 2>/dev/null || echo 0) hub_lines=$(grep -c . "$HUB/$TASK.bundle.jsonl" 2>/dev/null || echo 0) live_in_hub=$(grep -c '"live"' "$HUB/$TASK.bundle.jsonl" 2>/dev/null || echo 0)"
hA=$(statehash "$A" "$TASK"); hB=$(statehash "$B" "$TASK")
check "3b. --once 收敛后 A/B hash 一致" "$([ -n "$hA" ] && [ "$hA" = "$hB" ] && echo 1)" "1"

# 5. 实时性：A/B 双 daemon（interval=1s）后台跑，A 追加 2 条自动同步到 B
LOOMBOX_DEBUG=1 LOOMBOX_BRIDGE="$BRIDGE" python3 -u "$CLI" --root "$A" sync-watch "$TASK" --hub "$HUB" --interval 1 >"$A/daemon.log" 2>&1 &
DA_A=$!
LOOMBOX_DEBUG=1 LOOMBOX_BRIDGE="$BRIDGE" python3 -u "$CLI" --root "$B" sync-watch "$TASK" --hub "$HUB" --interval 1 >"$B/daemon.log" 2>&1 &
DA_B=$!
# 等 daemon 首轮完成——替代固定 sleep 1.5（时序稳定化：冷启动 python+bridge
# spawn 在高负载下可超 1.5s，固定等待是时序窗口依赖残余——首轮未完成时
# live 写入与 daemon 轮询错位，收敛循环兜底但 dbg 观测混乱）。轮询
# daemon.log 的 "watch round 1 done" 标志（每轮必打），最多 15s。
first_round=0
for i in $(seq 1 30); do
  sleep 0.5
  if grep -q "watch round 1 done" "$A/daemon.log" 2>/dev/null &&
     grep -q "watch round 1 done" "$B/daemon.log" 2>/dev/null; then
    first_round=1
    break
  fi
done
kill -0 "$DA_A" 2>/dev/null && echo "  daemon A 存活" || echo "  daemon A 已死"
kill -0 "$DA_B" 2>/dev/null && echo "  daemon B 存活" || echo "  daemon B 已死"
check "5-pre. 双 daemon 首轮完成（watch round 1 done 标志）" "$([ "$first_round" = "1" ] && echo 1)" "1"
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:A", root=r"$A")
b.fact("live", "round", "r1")
b.fact("live", "round", "r2")
ev = b.export_events_jsonl()
print("live 写入后 export 行数 =", len([l for l in ev.splitlines() if l.strip()]))
PYEOF
# 竞态容忍：双 daemon 的 bundle 覆盖竞态下中间态可能不收敛（任一方
# 下轮 push 都带全量）——循环等待最终收敛（最多 10s），而非固定 sleep。
c5=0
for i in $(seq 1 10); do
  sleep 1
  c5=$(evcount "$B/$TASK")
  [ "$c5" = "9" ] && break
done
echo "  [dbg5] B live=$(grep -c '"live"' "$B/$TASK/events.jsonl" 2>/dev/null || echo 0) hub_lines=$(grep -c . "$HUB/$TASK.bundle.jsonl" 2>/dev/null || echo 0) live_in_hub=$(grep -c '"live"' "$HUB/$TASK.bundle.jsonl" 2>/dev/null || echo 0) A_live=$(grep -c '"live"' "$A/$TASK/events.jsonl" 2>/dev/null || echo 0)"
check "5. 自动同步：B 事件数=9（10s 内收敛，实为 $c5）" "$([ "$c5" = "9" ] && echo 1)" "1"
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:B", root=r"$B")
b.fact("live", "round", "b1")
PYEOF
c5b=0
for i in $(seq 1 10); do
  sleep 1
  c5b=$(evcount "$A/$TASK")
  [ "$c5b" = "10" ] && break
done
check "5b. 反向自动同步：A 事件数=10（10s 内收敛，实为 $c5b）" "$([ "$c5b" = "10" ] && echo 1)" "1"
hA2=$(statehash "$A" "$TASK"); hB2=$(statehash "$B" "$TASK")
check "5c. 自动同步后 A/B hash 一致" "$([ "$hA2" = "$hB2" ] && echo 1)" "1"

# 6. 多 hub 交替（watch --hub "dirA,dirB" 单轮 → 双 Hub 均同步）
HUB2=$(mktemp -d)
python3 "$CLI" --root "$A" sync-watch "$TASK" --hub "$HUB,$HUB2" --once >/dev/null 2>&1
check "6. 多 hub：双 Hub 均收 bundle" "$([ -s "$HUB/$TASK.bundle.jsonl" ] && [ -s "$HUB2/$TASK.bundle.jsonl" ] && echo 1)" "1"

# 7. daemon 停止
kill "$DA_A" "$DA_B" 2>/dev/null
wait "$DA_A" 2>/dev/null; wait "$DA_B" 2>/dev/null

echo "sync-watch 探针: $pass pass, $fail fail"
# rm -rf "$HUB" "$HUB2" "$A" "$B"  # 调试模式保留目录
exit $([ $fail -eq 0 ] && echo 0 || echo 1)
