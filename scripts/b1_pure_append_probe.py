#!/usr/bin/env python3
"""B1 对照探针：隔离测量 apply_delta_events（v4 组合 data reload）后 rebuild 的内核阶段耗时。

固定 delta k=50，两档规模（N=1950 / N=9950），长驻 bridge + 内核 profiler
（profile op enable）读 rebuild stage 的 calls/elapsedMs——区分 rebuild.full
（全量重放）与 rebuild.fast_tail（B1 纯追加快速路径）。

场景：events op 灌 N 条 → snapshot 文本 + 50 条 delta JSONL 拼 v4 组合 data
（SDK 高频 reload 形态）→ load_box 走 import_box(快照段) + apply_delta_events
(delta 段) → rebuild。

O(增量) 验收口径：改后 N 变化时 rebuild 耗时近恒定（fast_tail 命中），
改前随 N 线性增长（rebuild.full 全量重放 O(N)）。
"""
from __future__ import annotations
import json, sys
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

K_DELTA = 50
AGENT = "agent:t"
TASK = "b1-v4"


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def run_case(bridge: BridgeLong, label: str, facts: int, delta: int,
             iters: int = 8) -> None:
    task = f"{TASK}-{facts}"
    # 1. 灌 N 条基线事件 → 取 LOOMDB1 快照文本
    r0 = bridge.call({"op": "events", "taskId": task, "agentId": AGENT,
                      "data": mk_events(1, facts), "reload": True})
    assert r0.get("ok"), r0
    snapshot = r0["snapshot"]
    assert snapshot.startswith("LOOMDB1")
    # 2. v4 组合 data：快照段 + delta JSONL（clock 严格 > N）
    combined = snapshot + "\n" + mk_events(facts + 1, delta)
    # 3. 路径锁死 + 多轮采样：profiler 开启 + 清零，iters 轮 reload 累计
    bridge.call({"op": "profile", "enable": True, "reset": True})
    r = None
    for _ in range(iters):
        r = bridge.call({"op": "events", "taskId": task, "agentId": AGENT,
                         "data": combined, "reload": True})
        assert r.get("ok"), r
    rep = json.loads(bridge.call({"op": "profile"})["profile"])
    stages = {k.strip(): v for k, v in rep.items()}
    fast = stages.get("rebuild.fast_tail", {}).get("calls", 0)
    full = stages.get("rebuild.full", {}).get("calls", 0)
    inc = stages.get("rebuild.incremental", {}).get("calls", 0)
    # rebuild stage 计时含嵌套口径（快照段 import rebuild + delta 段 rebuild）；
    # 多轮累计取单轮均值，消除 ms 精度采样噪声
    rb = stages.get("rebuild", {"calls": 0, "elapsedMs": 0})
    per = rb["elapsedMs"] / max(rb["calls"], 1)
    print(f"  [{label:9s} N={facts:5d} k={delta:3d} x{iters}] rebuild "
          f"{per:6.2f}ms/reload  fast_tail={fast} full={full} inc={inc}  "
          f"hash={r.get('stateHash', 'ERR')[:16]}")


def main() -> None:
    bridge = BridgeLong()
    try:
        for facts in (9950, 49750):
            run_case(bridge, f"N{facts + K_DELTA}", facts, K_DELTA)
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
