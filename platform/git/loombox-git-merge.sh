#!/usr/bin/env sh
# J6：自动三方合并——git merge 冲突时用 loombox 事件合并逻辑解决
#
# 配置：
#   .gitattributes:  *.jsonl merge=loombox
#   git config merge.loombox.driver "loombox-git-merge.sh %O %A %B"
#
# git merge driver 调用约定：
#   %O = ancestor (base) 文件路径
#   %A = ours (current) 文件路径——合并结果写入此文件
#   %B = theirs (other) 文件路径
#
# 合并策略：按事件 id 对齐——
#   - 仅 base 有的事件：删除（双方都删了或一方删了）
#   - 仅 ours/theirs 有：保留（单方新增）
#   - 双方都有且内容相同：保留
#   - 双方都有但内容不同：冲突时优先 ours（可改策略）

set -eu

ancestor=${1:-}
ours=${2:-}
theirs=${3:-}

if [ -z "$ancestor" ] || [ -z "$ours" ] || [ -z "$theirs" ]; then
  echo "usage: loombox-git-merge.sh <ancestor> <ours> <theirs>" >&2
  exit 1
fi

python3 - "$ancestor" "$ours" "$theirs" <<'PY'
import json, sys, hashlib

ancestor_path, ours_path, theirs_path = sys.argv[1], sys.argv[2], sys.argv[3]

def load_events(path):
    events = {}
    order = []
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
                        events[eid] = evt
                        order.append(eid)
                except json.JSONDecodeError:
                    continue
    except FileNotFoundError:
        pass
    return events, order

ancestor, ancestor_order = load_events(ancestor_path)
ours, ours_order = load_events(ours_path)
theirs, theirs_order = load_events(theirs_path)

ancestor_ids = set(ancestor.keys())
ours_ids = set(ours.keys())
theirs_ids = set(theirs.keys())

# 合并策略：
# 1.  ours 独有的：保留
# 2.  theirs 独有的：保留
# 3.  双方都有：
#     - 内容相同：保留一份
#     - 内容不同：优先 ours（J6 简化策略，未来可接 loombox compact 三方合并）
# 4.  仅 ancestor 有（双方都删了）：不保留

merged = {}

# ours 优先
for eid in ours_ids:
    merged[eid] = ours[eid]

# theirs 独有补充
for eid in theirs_ids - ours_ids:
    merged[eid] = theirs[eid]

# 合并输出顺序：ours 顺序优先，补充 theirs 独有的尾部
output_order = list(ours_order)
for eid in theirs_order:
    if eid not in output_order and eid in merged:
        output_order.append(eid)

# 写入 ours 文件（%A）
with open(ours_path, 'w') as f:
    for eid in output_order:
        evt = merged[eid]
        f.write(json.dumps(evt, ensure_ascii=False) + '\n')

# 统计
added_by_ours = len(ours_ids - ancestor_ids)
added_by_theirs = len(theirs_ids - ancestor_ids - ours_ids)
conflicts = len(ours_ids & theirs_ids) - len([
    eid for eid in ours_ids & theirs_ids
    if hashlib.sha256(json.dumps(ours[eid], sort_keys=True).encode()).hexdigest()
    == hashlib.sha256(json.dumps(theirs[eid], sort_keys=True).encode()).hexdigest()
])
print(f"merged: {added_by_ours} from ours, {added_by_theirs} from theirs, {conflicts} conflicts resolved (ours-wins)")
PY

# 退出码 0 = 合并成功
exit 0
