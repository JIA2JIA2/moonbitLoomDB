#!/usr/bin/env python3
"""B7 对照探针：equivalence_hash 归一化耗时。

长驻 bridge + 内核 profiler：主盒 10k facts 驻留 cache，equivalence_hash op
——canonical 缓存命中后的稳定态耗时 = 归一化 replace_all + utf8 编码 +
sha256（canonical stage 应为 0 calls——缓存命中不计，验证口径）。
B7 优化点：整串 replace_all（O(N) 扫描+分配 normalized 串）与 utf8_encode
（再一遍扫描+分配）合并为单遍归一化编码，直接产出字节流喂 sha256。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "b7-equiv"


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def run_case(bridge: BridgeLong, label: str) -> None:
    # 预热：触发 canonical 构建（首次 miss 不混入稳定态统计）
    r = bridge.call({"op": "equivalence_hash", "taskId": TASK,
                     "agentId": AGENT})
    assert r.get("ok"), r
    bridge.call({"op": "profile", "enable": True, "reset": True})
    times = []
    for _ in range(8):
        t0 = time.perf_counter()
        r = bridge.call({"op": "equivalence_hash", "taskId": TASK,
                         "agentId": AGENT})
        times.append((time.perf_counter() - t0) * 1000.0)
        assert r.get("ok"), r
    avg = sum(times) / len(times)
    p50 = sorted(times)[len(times) // 2]
    rep = json.loads(bridge.call({"op": "profile"})["profile"])
    stages = {k.strip(): v for k, v in rep.items()}
    canon = stages.get("canonical", {"calls": 0, "elapsedMs": 0})
    sha = stages.get("sha256", {"calls": 0, "elapsedMs": 0})
    print(f"  [{label:28s}] avg={avg:7.2f}ms  p50={p50:7.2f}ms  "
          f"canonical {canon['calls']} calls / "
          f"sha256 {sha['calls']} calls {sha['elapsedMs']:6.1f}ms")


def main() -> None:
    bridge = BridgeLong()
    try:
        r0 = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                          "data": mk_events(1, BASE), "reload": True})
        assert r0.get("ok"), r0
        run_case(bridge, "equivalence_hash stable")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
