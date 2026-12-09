#!/usr/bin/env bash
# Phase 2 轻服务 Hub 探针（分布式同步设计文档 §7 Phase 2）：
#   1. Hub server 启动（LOOMBOX_SYNC_TOKEN 鉴权开）+ healthz
#   2. 错误 token → 401 拒绝
#   3. A 建盒写 5 → sync-push（URL Hub）
#   4. B sync-pull（URL）→ 事件数=5、A/B hash 对齐
#   5. B 写 2 → push → A pull → 事件数=7、hash 一致（金标准）
#   6. 锚切片传输量对比：since={clock}:{count} 响应行数 < 全量
#   7. server 停止
set -u
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
REPO=$(dirname "$HERE")
CLI="$REPO/platform/cli/loombox.py"
BRIDGE="$REPO/_build/native/release/build/cmd/bridge/bridge.exe"
[ -x "$REPO/dist/loombox-bridge" ] && BRIDGE="$REPO/dist/loombox-bridge"
export LOOMBOX_BRIDGE="$BRIDGE"
export PATH="$HOME/.local/node/bin:$PATH"

PORT=7793
HUB=$(mktemp -d)
A=$(mktemp -d)
B=$(mktemp -d)
TOKEN="probe-token-123"
export LOOMBOX_SYNC_TOKEN="$TOKEN"
TASK="http-demo"

pass=0; fail=0
check() { if [ "$2" = "1" ]; then pass=$((pass+1)); echo "  ✅ $1"; else fail=$((fail+1)); echo "  ❌ $1"; fi }

# 1. Hub server 启动（token 开）
LOOMBOX_SYNC_TOKEN="$TOKEN" LOOMBOX_SYNC_HUB_DIR="$HUB" LOOMBOX_SYNC_HUB_PORT="$PORT" \
  node "$REPO/platform/sync-hub/server.mjs" >"$HUB/server.log" 2>&1 &
SERVER_PID=$!
for i in $(seq 1 20); do
  curl -s --max-time 2 "http://127.0.0.1:$PORT/healthz" >/dev/null 2>&1 && break
  sleep 0.5
done
healthz=$(curl -s --max-time 3 "http://127.0.0.1:$PORT/healthz")
check "1. Hub server healthz=ok" "$([ "$healthz" = "ok" ] && echo 1)" "1"

# 2. 错误 token → 401
rc401=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
  -H "Authorization: Bearer wrong-token" "http://127.0.0.1:$PORT/$TASK.bundle.jsonl")
check "2. 错误 token → 401 拒绝" "$([ "$rc401" = "401" ] && echo 1)" "1"

# 3. A 建盒写 5 条 → sync-push（URL Hub）
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.create(r"$TASK", agent="agent:A", root=r"$A")
b.set("status", "in-progress")
for i in range(4):
    b.fact("deploy", f"key{i}", f"v{i}")
PYEOF
push1=$(python3 "$CLI" --root "$A" sync-push "$TASK" --hub "http://127.0.0.1:$PORT" 2>&1)
check "3. A sync-push（URL Hub）→ hub 目录收 bundle" "$([ -s "$HUB/$TASK.bundle.jsonl" ] && echo 1)" "1"

# 4. B sync-pull（URL）→ 事件数=5、hash 对齐
python3 "$CLI" --root "$B" sync-pull "$TASK" --hub "http://127.0.0.1:$PORT" >/dev/null 2>&1
c4=$(grep -c . "$B/$TASK/events.jsonl" 2>/dev/null || echo 0)
check "4. B pull 后事件数=5（实为 $c4）" "$([ "$c4" = "5" ] && echo 1)" "1"
hA=$(python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(task='$TASK', root=r'$A').state_hash())" 2>/dev/null)
hB=$(python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(task='$TASK', root=r'$B').state_hash())" 2>/dev/null)
check "4b. A/B hash 对齐" "$([ -n "$hA" ] && [ "$hA" = "$hB" ] && echo 1)" "1"

# 5. B 写 2 → push → A pull → 事件数=7、hash 一致（金标准）
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:B", root=r"$B")
b.fact("deploy", "version", "v2")
b.set("status", "deployed")
PYEOF
python3 "$CLI" --root "$B" sync-push "$TASK" --hub "http://127.0.0.1:$PORT" >/dev/null 2>&1
python3 "$CLI" --root "$A" sync-pull "$TASK" --hub "http://127.0.0.1:$PORT" >/dev/null 2>&1
c5=$(grep -c . "$A/$TASK/events.jsonl" 2>/dev/null || echo 0)
check "5. A pull 后事件数=7（实为 $c5）" "$([ "$c5" = "7" ] && echo 1)" "1"
hA2=$(python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(task='$TASK', root=r'$A').state_hash())" 2>/dev/null)
hB2=$(python3 -c "
import sys
sys.path.insert(0, r'$REPO/platform/sdk/python')
from loomdb import LoomBox
print(LoomBox.open(task='$TASK', root=r'$B').state_hash())" 2>/dev/null)
check "5b. 金标准：A/B stateHash 一致" "$([ "$hA2" = "$hB2" ] && echo 1)" "1"

# 6. 锚切片传输量对比：A 追加 3 条 → push（bundle=10 行）→
#    since=5:5 的响应行数（头+3 delta=4）< 全量（11）
python3 - <<PYEOF
import sys
sys.path.insert(0, r"$REPO/platform/sdk/python")
from loomdb import LoomBox
b = LoomBox.open(r"$TASK", agent="agent:A", root=r"$A")
for i in range(3):
    b.fact("post", f"p{i}", f"pv{i}")
PYEOF
python3 "$CLI" --root "$A" sync-push "$TASK" --hub "http://127.0.0.1:$PORT" >/dev/null 2>&1
full_lines=$(curl -s --max-time 5 -H "Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:$PORT/$TASK.bundle.jsonl" | grep -c .)
sliced_lines=$(curl -s --max-time 5 -H "Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:$PORT/$TASK.bundle.jsonl?since=5:5" | grep -c .)
check "6. 锚切片：全量 $full_lines 行 → since 切片 $sliced_lines 行（更少）" \
  "$([ "$sliced_lines" -lt "$full_lines" ] && [ "$full_lines" -ge 10 ] && echo 1)" "1"
check "6b. 全量含 10 事件行" "$([ "$full_lines" -ge 11 ] && echo 1)" "1"

# 7. server 停止
kill "$SERVER_PID" 2>/dev/null
wait "$SERVER_PID" 2>/dev/null

echo "sync-hub-http 探针: $pass pass, $fail fail"
rm -rf "$HUB" "$A" "$B"
exit $([ $fail -eq 0 ] && echo 0 || echo 1)
