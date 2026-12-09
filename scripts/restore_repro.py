#!/usr/bin/env python3
"""restore 回归最小复现（调试用探针，不入聚合链）。"""
import json
import os
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "platform", "sdk", "python"))
from loomdb import LoomBox  # noqa: E402

TMP = tempfile.mkdtemp(prefix="restore_repro_")
box = LoomBox.create("t1", agent="planner", root=TMP)

box.set("status", "ok")                          # clock=1
box.fact("svc", "status", "a")                   # clock=2
box.snapshot()                                   # checkpoint 应含 #1 #2
box.set("status", "ok2")                         # clock=3
box.set("status", "ok3")                         # clock=4

# 盘面观察
lines = [l for l in box.events_path.read_text().splitlines() if l.strip()]
ids = [json.loads(l).get("id", "?") for l in lines]
print(f"[probe] 盘上 events.jsonl {len(lines)} 行 id={ids}")
cp_path = box.store.checkpoint_path("t1")
if cp_path.exists():
    cp = json.loads(cp_path.read_text())
    print(f"[probe] checkpoint.json clock={cp.get('clock')}")
else:
    print("[probe] checkpoint.json 不存在")

# _data() 观察组合段
data = box._data()
data_lines = [l for l in data.splitlines() if l.strip()]
print(f"[probe] _data() 共 {len(data_lines)} 行：")
for l in data_lines:
    print(f"[probe]   {l[:100]}")

# restore
r = box.restore_from_checkpoint()
print(f"[probe] restore: eventCount={r.get('eventCount')} clock={r.get('clock')}")

# restore 后盘面
lines2 = [l for l in box.events_path.read_text().splitlines() if l.strip()]
ids2 = [json.loads(l).get("id", "?") for l in lines2]
print(f"[probe] restore 后盘上 events.jsonl {len(lines2)} 行 id={ids2}")

ok = r.get("eventCount") == 4
ctx = box.context()
status = ctx.get("status")
ok = ok and status == "ok3"
print(f"[probe] status={status} -> {'✅ PASS' if ok else '❌ FAIL'}")
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
