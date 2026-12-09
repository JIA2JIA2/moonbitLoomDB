#!/usr/bin/env bash
# Phase 0 sync-git 探针（分布式同步设计文档 §7.1 五步金标准）：
#   1. 目录 A 建 task 写 N 条 → sync-export（bundle=LOOMSYNC1 头+双锚+events）
#   2. 目录 B sync-import → B 事件数=N、A/B hash 对齐（同 taskId）
#   3. 目录 B 追加 M 条 → sync-export
#   4. 目录 A sync-import → 事件数=N+M、A/B stateHash 一致（金标准）
#   5. A 重放导入（幂等）→ 事件数不变（merge_events 按 id 去重幂等）
# 「git-as-transport」=bundle 文件放入共享目录（语义验证不依赖 git 搬运本身）。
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

SHARED=$(mktemp -d)      # 共享交换目录（git-as-transport 语义）
A=$(mktemp -d)           # 机器 A
B=$(mktemp -d)           # 机器 B
TASK="sync-demo"

# 1. 目录 A 建盒写 5 条（1 set + 3 fact + 1 observe）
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
if [ $? -eq 0 ]; then check "1. A 建盒写 5 条" "1"; else check "1. A 建盒写 5 条" "0"; fi

# 2. A sync-export → 共享目录（git-as-transport：bundle 进 git 管理的目录）
python3 "$CLI" --root "$A" sync-export "$TASK" --out "$SHARED/$TASK.bundle.jsonl" >/dev/null 2>&1
check "2. A sync-export 产出 bundle" "$([ -s "$SHARED/$TASK.bundle.jsonl" ] && echo 1)" "1"
check "2b. bundle 头为 LOOMSYNC1" "$(head -1 "$SHARED/$TASK.bundle.jsonl" | grep -c LOOMSYNC1)" "1"

# 3. B sync-import（新机器首导入：本地盒不存在自动建）
python3 "$CLI" --json --root "$B" sync-import --bundle "$SHARED/$TASK.bundle.jsonl" >/dev/null 2>&1
c3=$(evcount "$B/$TASK"); check "3. B sync-import 后事件数=5（实为 $c3）" "$([ "$c3" = "5" ] && echo 1)" "1"
hA1=$(statehash "$A" "$TASK"); hB1=$(statehash "$B" "$TASK")
check "3b. A/B hash 对齐（同 taskId）" "$([ -n "$hA1" ] && [ "$hA1" = "$hB1" ] && echo 1)" "1"

# 4. B 追加 2 条 → sync-export → A sync-import → 事件数=7
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:B", root=r"$B")
b.fact("deploy", "version", "v2")
b.set("status", "deployed")
PYEOF
python3 "$CLI" --root "$B" sync-export "$TASK" --out "$SHARED/$TASK.bundle.jsonl" >/dev/null 2>&1
python3 "$CLI" --json --root "$A" sync-import --bundle "$SHARED/$TASK.bundle.jsonl" >/dev/null 2>&1
c4=$(evcount "$A/$TASK"); check "4. A sync-import 后事件数=7（实为 $c4）" "$([ "$c4" = "7" ] && echo 1)" "1"
hA2=$(statehash "$A" "$TASK"); hB2=$(statehash "$B" "$TASK")
check "4b. 金标准：A/B stateHash 一致" "$([ -n "$hA2" ] && [ "$hA2" = "$hB2" ] && echo 1)" "1"
statA=$(python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(r'$TASK', agent='agent:A', root=r'$A').context()['status'])
" 2>/dev/null)
check "4c. A 的 status=deployed（B 的覆盖写生效）" "$([ "$statA" = "deployed" ] && echo 1)" "1"

# 5. 幂等：A 重放导入同一 bundle → 事件数不变
python3 "$CLI" --json --root "$A" sync-import --bundle "$SHARED/$TASK.bundle.jsonl" >/dev/null 2>&1
c5=$(evcount "$A/$TASK"); check "5. 重放导入幂等（事件数不变=7，实为 $c5）" "$([ "$c5" = "7" ] && echo 1)" "1"

echo "sync-git 探针: $pass pass, $fail fail"
rm -rf "$SHARED" "$A" "$B"
exit $([ $fail -eq 0 ] && echo 0 || echo 1)
