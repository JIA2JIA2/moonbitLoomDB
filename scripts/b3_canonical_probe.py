#!/usr/bin/env python3
"""B3 对照探针：写后首次 state_hash() 的 canonical 构建段增量收益。

长驻 bridge + 内核 profiler（profile op enable）：主盒 10k facts 驻留
cache，每轮 put_fact 写 1 条（增量失效 hash/canonical 缓存）→ state_hash
op（写后首次读，全量重算路径）→ 分解 canonical / sha256 / 行命中率。

改后预期：canonical 构建段 O(受影响段)（行缓存锚命中，仅新行生成），
sha256 为「哈希值不变」契约的 O(N) 数学下限；line_hit ≈ 10k、line_miss ≈ 1。
改前：canonical_builder 全量行拼接（无行缓存）。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "b3-canonical"
ITER = 8


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def main() -> None:
    bridge = BridgeLong()
    try:
        r0 = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                          "data": mk_events(1, BASE), "reload": True})
        assert r0.get("ok"), r0
        bridge.call({"op": "profile", "enable": True, "reset": True})
        times = []
        for i in range(ITER):
            # 写 1 条新 fact（append 增量失效 canonical/hash 缓存）；
            # omitStateHash=true 使 apply 内不计算——state_hash op 才是写后首次
            r = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                             "protocolVersion": 4, "omitStateHash": True,
                             "ops": [{"op": "put_fact", "subject": "repo",
                                      "predicate": f"p_new_{i}",
                                      "object": f"v_new_{i}"}]})
            assert r.get("ok"), r
            # 写后首次 state_hash（全量重算路径）
            t0 = time.perf_counter()
            r = bridge.call({"op": "state_hash", "taskId": TASK,
                             "agentId": AGENT})
            times.append((time.perf_counter() - t0) * 1000.0)
            assert r.get("ok"), r
        avg = sum(times) / len(times)
        p50 = sorted(times)[len(times) // 2]
        print(f"  [state_hash after write x{ITER}] avg={avg:7.2f}ms  p50={p50:7.2f}ms")
        rep = json.loads(bridge.call({"op": "profile"})["profile"])
        stages = {k.strip(): v for k, v in rep.items()}
        for name in ("canonical", "sha256", "canonical.line_hit",
                     "canonical.line_miss"):
            st = stages.get(name)
            if st:
                per = st["elapsedMs"] / max(st["calls"], 1)
                print(f"    {name:22s} {st['calls']:5d} calls  "
                      f"{st['elapsedMs']:7.1f}ms total  {per:6.3f}ms/call")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
