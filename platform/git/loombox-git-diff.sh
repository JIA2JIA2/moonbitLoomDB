#!/usr/bin/env sh
# J6：大盒 diff 行级稳定——按事件 id 对齐 diff
#
# 普通 git diff 对 JSONL 事件文件：事件 id 变了（重写/合并后）会导致
# 整行增删，难以阅读。本脚本按事件 id 对齐：相同 id 的事件只显示
# 内容变化，新增/删除的 id 单独列出。
#
# 用法：git diff --ext-diff <events.jsonl>
#   或直接：loombox-git-diff.sh <old-file> <new-file>
#
# 输出格式：
#   + id:event-id   (新增事件)
#   - id:event-id   (删除事件)
#   ~ id:event-id   (内容变化)
#   = id:event-id   (未变)

set -eu

old_file=${1:-}
new_file=${2:-}

if [ -z "$old_file" ] || [ -z "$new_file" ]; then
  echo "usage: loombox-git-diff.sh <old-file> <new-file>" >&2
  exit 1
fi

# 提取事件 id 和内容的 Python 脚本
python3 - "$old_file" "$new_file" <<'PY'
import json, sys, hashlib

old_path, new_path = sys.argv[1], sys.argv[2]

def load_events(path):
    events = {}
    try:
        with open(path, 'r') as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    evt = json.loads(line)
                    eid = evt.get('id', '')
                    if eid:
                        # 用内容 hash 判定是否变化（忽略行序）
                        content = json.dumps(evt, sort_keys=True)
                        events[eid] = hashlib.sha256(content.encode()).hexdigest()
                except json.JSONDecodeError:
                    continue
    except FileNotFoundError:
        pass
    return events

old_events = load_events(old_path)
new_events = load_events(new_path)

old_ids = set(old_events.keys())
new_ids = set(new_events.keys())

added = new_ids - old_ids
removed = old_ids - new_ids
changed = {eid for eid in old_ids & new_ids if old_events[eid] != new_events[eid]}
unchanged = old_ids & new_ids - changed

for eid in sorted(added):
    print(f"+ id:{eid}")
for eid in sorted(removed):
    print(f"- id:{eid}")
for eid in sorted(changed):
    print(f"~ id:{eid}")

total = len(added) + len(removed) + len(changed)
if total == 0:
    print("(no changes)")
else:
    print(f"\n{len(added)} added, {len(removed)} removed, {len(changed)} changed, {len(unchanged)} unchanged")
PY
