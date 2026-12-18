#!/usr/bin/env python3
"""B6 对照探针：snapshot_at（asOf）两形态耗时。

长驻 bridge + 内核 profiler：主盒 10k facts 驻留 cache，snapshot_at op
（不回传大 content、content 服务端生成计入耗时）——
- 末位时点（E{N}）：B6 快路径命中——prefix 状态 == 主盒状态，零重放零拷贝
  （改前 = prefix_box 全量重放 O(N)）；
- 中点时点（E5k）：前缀状态提取语义必需重放（改前改后同为 prefix_box
  路径，验证无回归）。
rebuild stage calls 锁死路径命中（改后末位 0 次；改前两形态各 1 次）。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "b6-snap"


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def run_case(bridge: BridgeLong, label: str, at: str) -> None:
    bridge.call({"op": "profile", "enable": True, "reset": True})
    times = []
    for _ in range(8):
        t0 = time.perf_counter()
        r = bridge.call({"op": "snapshot_at", "taskId": TASK,
                         "agentId": AGENT, "at": at})
        times.append((time.perf_counter() - t0) * 1000.0)
        assert r.get("ok"), r
    avg = sum(times) / len(times)
    p50 = sorted(times)[len(times) // 2]
    rep = json.loads(bridge.call({"op": "profile"})["profile"])
    stages = {k.strip(): v for k, v in rep.items()}
    rb = stages.get("rebuild", {"calls": 0, "elapsedMs": 0})
    per = rb["elapsedMs"] / max(rb["calls"], 1)
    print(f"  [{label:20s}] avg={avg:7.2f}ms  p50={p50:7.2f}ms  "
          f"rebuild {rb['calls']} calls {rb['elapsedMs']:6.1f}ms "
          f"({per:5.2f}ms/call)")


def main() -> None:
    bridge = BridgeLong()
    try:
        r0 = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                          "data": mk_events(1, BASE), "reload": True})
        assert r0.get("ok"), r0
        run_case(bridge, "at end (B6 fast path)", f"agent:t#{BASE}")
        run_case(bridge, "at mid (full replay)", f"agent:t#{BASE // 2}")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
