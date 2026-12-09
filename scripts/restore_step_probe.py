#!/usr/bin/env python3
"""restore 回归逐步探针：观察每步 bridge 回传 appendedEvents 与盘面（调试用）。"""
import json
import os
import shutil
import sys
import tempfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "platform", "sdk", "python"))
from loomdb import LoomBox  # noqa: E402

TMP = tempfile.mkdtemp(prefix="restore_step_")
box = LoomBox.create("t1", agent="planner", root=TMP)


def disk(tag: str) -> None:
    lines = [l for l in box.events_path.read_text().splitlines() if l.strip()]
    ids = []
    for l in lines:
        ev = json.loads(l)
        ids.append(f"{ev.get('id')}@{ev.get('clock')}:{str(ev.get('payload'))[:30]}")
    snap = "无"
    if box.store.has_snapshot("t1"):
        a = box.store.snapshot_anchor("t1")
        snap = f"anchor={a}"
    print(f"[{tag}] 盘面 {len(lines)} 行: {ids}")
    print(f"[{tag}] 快照 {snap} cached={box.bridge.is_cached('t1')}")


r = box.set("status", "ok")
print(f"[set ok] appendedEvents={r.get('appendedEvents', '')[:60]!r} evCount={r.get('eventCount')}")
disk("set ok")

r = box.fact("svc", "status", "a")
print(f"[fact] appendedEvents={r.get('appendedEvents', '')[:60]!r} evCount={r.get('eventCount')}")
disk("fact")

box.snapshot()
disk("snapshot")

r = box.set("status", "ok2")
print(f"[set ok2] appendedEvents={r.get('appendedEvents', '')[:80]!r} evCount={r.get('eventCount')}")
disk("set ok2")

r = box.set("status", "ok3")
print(f"[set ok3] appendedEvents={r.get('appendedEvents', '')[:80]!r} evCount={r.get('eventCount')}")
disk("set ok3")

r = box.restore_from_checkpoint()
print(f"[restore] eventCount={r.get('eventCount')} clock={r.get('clock')}")
disk("restore")

print(f"[final] status={box.read('status') if hasattr(box, 'read') else '?'}")
shutil.rmtree(TMP, ignore_errors=True)
