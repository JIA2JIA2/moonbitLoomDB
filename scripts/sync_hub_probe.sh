#!/usr/bin/env bash
# Phase 1 静态 Hub 探针（分布式同步设计文档 §7 阶段路线）：
# 三目录模拟两机器 + Hub（静态目录=对象存储模拟）：
#   1. A 建盒写 5 条 → sync-push（Hub 收 A bundle）
#   2. B sync-pull → B 事件数=5、A/B hash 对齐
#   3. B 写 2 条 → sync-push（Hub 收 B bundle，覆盖）→ A sync-pull → 事件数=7
#   4. 金标准：A/B stateHash 一致、status=deployed 覆盖写生效
#   5. A 写 1 条 → push → B pull → 多轮收敛（事件数=8、hash 一致）
# 收敛语义：merge_events id 去重幂等 + compare_event 全序确定性（§6-1 实证）。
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
ctxstatus() { python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(task='$2', root=r'$1').context()['status'])
" 2>/dev/null; }

HUB=$(mktemp -d)         # Hub 静态目录（对象存储模拟）
A=$(mktemp -d)           # 机器 A
B=$(mktemp -d)           # 机器 B
TASK="hub-demo"

# 1. A 建盒写 5 条 → sync-push
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.create(r"$TASK", agent="agent:A", root=r"$A")
b.set("status", "in-progress")
b.fact("deploy", "service", "api-gateway")
b.fact("deploy", "env", "prod")
b.fact("deploy", "region", "cn-north")
b.observe("ci", "pass", "unit tests green")
PYEOF
check "1. A 建盒写 5 条" "1"
python3 "$CLI" --root "$A" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
check "1b. A push → Hub 收 bundle" "$([ -s "$HUB/$TASK.bundle.jsonl" ] && echo 1)" "1"

# 2. B sync-pull → 事件数=5、hash 对齐
LOOMBOX_DEBUG=1 python3 "$CLI" --root "$B" sync-pull "$TASK" --hub "$HUB" 2>&1 | rg "DEBUG" || true
c2=$(evcount "$B/$TASK"); check "2. B pull 后事件数=5（实为 $c2）" "$([ "$c2" = "5" ] && echo 1)" "1"
hA=$(statehash "$A" "$TASK"); hB=$(statehash "$B" "$TASK")
check "2b. A/B hash 对齐" "$([ -n "$hA" ] && [ "$hA" = "$hB" ] && echo 1)" "1"

# 3. B 写 2 条 → push（覆盖 Hub）→ A pull → 事件数=7
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:B", root=r"$B")
b.fact("deploy", "version", "v2")
b.set("status", "deployed")
PYEOF
python3 "$CLI" --root "$B" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
LOOMBOX_DEBUG=1 python3 "$CLI" --root "$A" sync-pull "$TASK" --hub "$HUB" 2>&1 | rg "DEBUG" || true
c3=$(evcount "$A/$TASK"); check "3. A pull 后事件数=7（实为 $c3）" "$([ "$c3" = "7" ] && echo 1)" "1"

# 4. 金标准：A/B hash 一致 + status=deployed
hA2=$(statehash "$A" "$TASK"); hB2=$(statehash "$B" "$TASK")
check "4. 金标准：A/B stateHash 一致" "$([ -n "$hA2" ] && [ "$hA2" = "$hB2" ] && echo 1)" "1"
sA=$(ctxstatus "$A" "$TASK")
check "4b. A status=deployed（B 覆盖写生效）" "$([ "$sA" = "deployed" ] && echo 1)" "1"

# 5. A 写 1 条 → push → B pull → 多轮收敛（事件数=8、hash 一致）
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:A", root=r"$A")
b.fact("post", "sync", "round3")
PYEOF
python3 "$CLI" --root "$A" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
LOOMBOX_DEBUG=1 python3 "$CLI" --root "$B" sync-pull "$TASK" --hub "$HUB" 2>&1 | rg "DEBUG" || true
c5=$(evcount "$B/$TASK"); check "5. 多轮收敛：B 事件数=8（实为 $c5）" "$([ "$c5" = "8" ] && echo 1)" "1"
hA3=$(statehash "$A" "$TASK"); hB3=$(statehash "$B" "$TASK")
check "5b. 多轮收敛：A/B hash 一致" "$([ "$hA3" = "$hB3" ] && echo 1)" "1"

# 6. 离线丢失窗口消除（P1 增强：push 前自动 pull+merge）：
#    A 离线写 2 条（不经 Hub）→ B push（Hub 收 B bundle 不含 A 的新事件）→
#    A sync-push（自动 pull+merge：A 先合并 Hub 状态再导出——bundle 完整）
#    → B pull 即得 A 的离线事件（修复前 B 拿不到，丢失窗口=A 下次 push）
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:B", root=r"$B")
b.fact("note", "writer", "B-pushed-first")
PYEOF
python3 "$CLI" --root "$B" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:A", root=r"$A")
b.fact("note", "writer", "A-offline-1")
b.fact("note", "writer", "A-offline-2")
PYEOF
python3 "$CLI" --root "$A" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
LOOMBOX_DEBUG=1 python3 "$CLI" --root "$B" sync-pull "$TASK" --hub "$HUB" 2>&1 | rg "DEBUG" || true
c6=$(evcount "$B/$TASK"); check "6. 离线场景：B pull 后事件数=11（实为 $c6）" "$([ "$c6" = "11" ] && echo 1)" "1"
noteB=$(python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
facts = LoomBox.open(task='$TASK', root=r'$B').context()['facts']
print(','.join(f['object'] for f in facts if f['subject']=='note'))
" 2>/dev/null)
check "6b. B 读到 A 的离线事件 A-offline-2" "$(echo "$noteB" | grep -c 'A-offline-2')" "1"

# 7. 双向离线变更多轮后的最终收敛
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:A", root=r"$A")
b.fact("final", "marker", "converged")
PYEOF
python3 "$CLI" --root "$A" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
LOOMBOX_DEBUG=1 python3 "$CLI" --root "$B" sync-pull "$TASK" --hub "$HUB" 2>&1 | rg "DEBUG" || true
python3 "$CLI" --root "$B" sync-push "$TASK" --hub "$HUB" >/dev/null 2>&1
LOOMBOX_DEBUG=1 python3 "$CLI" --root "$A" sync-pull "$TASK" --hub "$HUB" 2>&1 | rg "DEBUG" || true
hA4=$(statehash "$A" "$TASK"); hB4=$(statehash "$B" "$TASK")
check "7. 双向 push/pull 后最终 hash 一致" "$([ -n "$hA4" ] && [ "$hA4" = "$hB4" ] && echo 1)" "1"

echo "sync-hub 探针: $pass pass, $fail fail"
rm -rf "$HUB" "$A" "$B"
exit $([ $fail -eq 0 ] && echo 0 || echo 1)
