#!/usr/bin/env python3
"""C8 对照探针：aggregate 分组聚合耗时。

长驻 bridge + 内核 profiler：主盒 10k facts 驻留 cache，aggregate op——
- groupBy=kind：C8 倒排直取路径（kind_positions 数组长度即计数，
  O(kind 数) 替代 O(命中数) 全量遍历）；
- groupBy=predicate：field 分组维持全量遍历（field_positions 拼接键无
  按字段分组结构，高基数前缀枚举反慢——回归口径，验证无劣化）。
canonical/index stage 应为 0 calls（缓存命中，验证口径）。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "c8-agg"


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def run_case(bridge: BridgeLong, label: str, group_by: str) -> None:
    # 预热：触发 search_index/倒排构建（首次 miss 不混入稳定态统计）
    r = bridge.call({"op": "aggregate", "taskId": TASK, "agentId": AGENT,
                     "groupBy": group_by})
    assert r.get("ok"), r
    bridge.call({"op": "profile", "enable": True, "reset": True})
    times = []
    for _ in range(8):
        t0 = time.perf_counter()
        r = bridge.call({"op": "aggregate", "taskId": TASK, "agentId": AGENT,
                         "groupBy": group_by})
        times.append((time.perf_counter() - t0) * 1000.0)
        assert r.get("ok"), r
    avg = sum(times) / len(times)
    p50 = sorted(times)[len(times) // 2]
    print(f"  [{label:24s}] avg={avg:7.2f}ms  p50={p50:7.2f}ms")


def main() -> None:
    bridge = BridgeLong()
    try:
        r0 = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                          "data": mk_events(1, BASE), "reload": True})
        assert r0.get("ok"), r0
        run_case(bridge, "groupBy=kind (inverted)", "kind")
        run_case(bridge, "groupBy=predicate (scan)", "predicate")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
