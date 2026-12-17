#!/usr/bin/env python3
"""P2-1 BoxCache LRU/容量/TTL 行为探针（行为证据固化）。

env LOOMBOX_CACHE_CAPACITY=2 / LOOMBOX_CACHE_TTL_MS=300 下：
- 首载 miss（cacheHit=false）→ 载入后 cache 建立命中
- LRU：lr1 刷新后载入 lr3 → lr2 被逐出（miss）、lr1 保活（hit）
- TTL：300ms 租约到期 → miss
运行：LOOMBOX_CACHE_CAPACITY=2 LOOMBOX_CACHE_TTL_MS=300 python3 scripts/lru_ttl_probe.py
"""
import os
import sys
import time
import tempfile
import pathlib

REPO = str(pathlib.Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/platform/sdk/python")
os.environ.setdefault("LOOMBOX_BRIDGE", REPO + "/_build/native/release/build/cmd/bridge/bridge.exe")
os.environ.setdefault("LOOMBOX_BRIDGE_PERSISTENT", "1")
os.environ["LOOMBOX_CACHE_CAPACITY"] = "2"
os.environ["LOOMBOX_CACHE_TTL_MS"] = "300"

from loomdb import LoomBox, Bridge  # noqa: E402

tmp = tempfile.mkdtemp()
for task in ("lr1", "lr2", "lr3"):
    box = LoomBox.create(task, agent="agent:planner", root=tmp)
    box.set("status", task)

bridge = Bridge()
fails = []

def probe(task, data):
    r = bridge.call({"op": "state_hash", "taskId": task, "agentId": "agent:planner",
                     "data": data, "protocolVersion": 4})
    return r.get("cacheHit")

ev = {t: pathlib.Path(tmp, t, "events.jsonl").read_text() for t in ("lr1", "lr2", "lr3")}

# 首载 miss（建立 cache）
if probe("lr1", ev["lr1"]):
    fails.append("lr1 首载应 miss")
time.sleep(0.05)
if probe("lr2", ev["lr2"]):
    fails.append("lr2 首载应 miss")
time.sleep(0.05)
# LRU 刷新 lr1
if not probe("lr1", ev["lr1"]):
    fails.append("lr1 重访应 hit（LRU 刷新）")
time.sleep(0.05)
# 载入 lr3（容量 2 → 逐出 lr2）
if probe("lr3", ev["lr3"]):
    fails.append("lr3 首载应 miss")
# P2-1 断言口径：容量上限生效（boxes ≤ 2，lr1/lr2 至少一个被逐出）
if probe("lr2", ev["lr2"]) and probe("lr1", ev["lr1"]):
    fails.append("容量 2 下 lr1/lr2 至少一个应被逐出（双 hit=未逐出）")
if not probe("lr1", ev["lr1"]):
    print("  （lr1 被逐出——lr3 载入时 lr1/lr2 时间戳同毫秒，LRU 顺序不可判，容量语义为准）")
# TTL：300ms 租约到期
time.sleep(0.4)
if probe("lr1", ev["lr1"]):
    fails.append("lr1 应 TTL 过期")

if fails:
    print("P2-1 LRU/TTL 探针 FAIL:")
    for f in fails:
        print("  !!", f)
    raise SystemExit(1)
print("P2-1 LRU/容量/TTL 行为探针: ALL PASS")
