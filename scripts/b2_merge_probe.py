#!/usr/bin/env python3
"""B2 对照探针：merge_events 复用增量路径的内核阶段耗时。

长驻 bridge + 内核 profiler（profile op enable）读 rebuild stage 的
calls/elapsedMs，两种 merge 形态分别量化：
- delta 形态：对端 = 主盒快照副本 + 5k 追加（新增事件 clock 全 > 主盒 max，
  merge_suffix_eligible 命中）→ B2 增量路径免全量 rebuild；
- fork 形态：对端独立 5k（clock 与主盒重叠）→ 语义刚性回退全量路径
  （预期无收益，验证无回归）。

cache 命中主盒（merge op 不带 data），隔离 merge 本体耗时。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
DELTA = 5000
AGENT = "agent:t"
FORK_AGENT = "agent:t2"
TASK = "b2-main"
ITER = 5


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def bench(label: str, fn, iters: int) -> None:
    times = []
    for _ in range(iters):
        t0 = time.perf_counter()
        fn()
        times.append((t0 - time.perf_counter()) * -1000.0)
    avg = sum(times) / len(times)
    p50 = sorted(times)[len(times) // 2]
    print(f"  [{label:24s}] avg={avg:8.2f}ms  p50={p50:8.2f}ms")


def run(bridge: BridgeLong) -> None:
    # 主盒灌入并驻留 cache（merge op 不带 data → cache 命中，隔离 merge 本体）
    r0 = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                      "data": mk_events(1, BASE), "reload": True})
    assert r0.get("ok"), r0
    # delta 形态：otherData 仅 5k 新事件（clock 10001-15000 > 主盒 max）——
    # SDK delta sync 的真实负载（delta_events 只传增量行，D1 治理前形态）
    delta_other = mk_events(BASE + 1, DELTA)
    # fork 形态：对端独立 5k（clock 与主盒重叠）
    fork_other = mk_events(1, DELTA, FORK_AGENT)

    for label, other in (("delta (B2 incremental)", delta_other),
                         ("fork (full rebuild)", fork_other)):
        bridge.call({"op": "profile", "enable": True, "reset": True})
        bench(label,
              lambda o=other: bridge.call({"op": "merge", "taskId": TASK,
                                           "agentId": AGENT, "otherData": o,
                                           "protocolVersion": 4}),
              ITER)
        rep = json.loads(bridge.call({"op": "profile"})["profile"])
        stages = {k.strip(): v for k, v in rep.items()}
        rb = stages.get("rebuild", {"calls": 0, "elapsedMs": 0})
        per = rb["elapsedMs"] / max(rb["calls"], 1)
        print(f"    rebuild stage: {rb['calls']} calls, {per:6.2f}ms/call "
              f"({rb['elapsedMs']:.1f}ms total / {ITER} iters)")


def main() -> None:
    bridge = BridgeLong()
    try:
        run(bridge)
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
