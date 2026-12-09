#!/usr/bin/env bash
# Shell SDK 端到端探针：create/list/context/set/fact/timeline/health
set -u
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
REPO=$(dirname "$HERE")
ROOT=$(mktemp -d)
export LOOMBOX_ROOT="$ROOT/t1"
export LOOMBOX_BRIDGE="$REPO/_build/native/release/build/cmd/bridge/bridge.exe"
pass=0; fail=0
check() { if [ "$2" = "1" ]; then pass=$((pass+1)); echo "  ✅ $1"; else fail=$((fail+1)); echo "  ❌ $1"; fi }

# 1. create
agent=$(sh "$REPO/platform/sdk/shell/loombox.sh" create demo-task agent:ci 2>&1)
check "create 返回 agent=$agent" "$([ "$agent" = "agent:ci" ] && echo 1)"
check "box.json 落盘" "$([ -f "$ROOT/t1/demo-task/box.json" ] && echo 1)" "1"

# 2. list
items=$(sh "$REPO/platform/sdk/shell/loombox.sh" list "$LOOMBOX_ROOT" 2>&1)
check "list 列出 demo-task" "$(echo "$items" | grep -c demo-task)" "1"

# 3. set（写路径：data=events 全量 + appendedEvents 追加）
r=$(sh "$REPO/platform/sdk/shell/loombox.sh" set demo-task status in-progress 2>&1)
ok=$(echo "$r" | grep -c '"ok":true')
evcount=$(grep -c . "$LOOMBOX_ROOT/demo-task/events.jsonl" 2>/dev/null || echo 0)
check "set ok" "${ok:-0}" "1"
check "set 后盘面 1 行" "$evcount" "1"

# 4. fact（第二次写：appendedEvents 追加 → 盘面 2 行）
sh "$REPO/platform/sdk/shell/loombox.sh" fact demo-task deploy service api-gateway >/dev/null 2>&1
evcount=$(grep -c . "$LOOMBOX_ROOT/demo-task/events.jsonl" 2>/dev/null || echo 0)
check "fact 后盘面 2 行（appended 追加）" "$([ "$evcount" = "2" ] && echo 1)"

# 5. context（读回含 status 与 fact）
ctx=$(sh "$REPO/platform/sdk/shell/loombox.sh" context demo-task 2>&1)
check "context 含 status=in-progress" "$(echo "$ctx" | grep -c '"status":"in-progress"')" "1"
check "context 含 fact api-gateway" "$(echo "$ctx" | grep -c 'api-gateway')" "1"

# 6. timeline
tl=$(sh "$REPO/platform/sdk/shell/loombox.sh" timeline demo-task 2>&1)
check "timeline 非空" "$([ ${#tl} -gt 50 ] && echo 1)" "1"

# 7. health
hp=$(sh "$REPO/platform/sdk/shell/loombox.sh" health demo-task 2>&1)
check "health 含 contradictions" "$(echo "$hp" | grep -c contradictions)" "1"

# 8. Python SDK 互读（跨 SDK 一致性）
cross=$(python3 -c "
import sys, json
sys.path.insert(0, '$REPO/platform/sdk/python')
from loomdb import LoomBox
b = LoomBox.open('demo-task', agent='agent:ci', root='$LOOMBOX_ROOT')
ctx = b.context()
print(ctx['status'], len(ctx['facts']))
" 2>&1)
check "Python SDK 互读 status/facts（跨 SDK）" "$([ "$cross" = "in-progress 1" ] && echo 1)"

echo "Shell SDK 探针: $pass pass, $fail fail"
exit $([ $fail -eq 0 ] && echo 0 || echo 1)
