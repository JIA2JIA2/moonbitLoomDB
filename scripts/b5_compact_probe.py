#!/usr/bin/env python3
"""B5 对照探针：compact 的 rebuild 次数与耗时。

长驻 bridge + 内核 profiler（profile op enable）：主盒 10k facts 驻留
cache，两形态分别量化 compact 本体——
- 全切（无 at）：suffix 空——改前 #2 = base copy + 空 replay；
  改后 prefix_box 方案消除 #2 全部（base copy + invalidate + hash 重算）。
- at 切点（prefix 5k / suffix 5k）：改前 #2 = suffix 重放 + base copy；
  改后消除，主盒派生状态全程不被碰（hash/搜索/行缓存全保留）。
路径命中以 rebuild stage calls 锁死（改后 1 次 = prefix_box 归约唯一
rebuild；改前 2 次）。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
        }))
    return "\n".join(lines)


def run_case(bridge: BridgeLong, label: str, task: str, at, iters: int = 8) -> None:
    # 每轮重新灌盒（compact 改变事件视图——独立采样需重置）；profile 在
    # 灌盒后 reset（隔离灌盒自身的 rebuild），python 侧累加各轮读数。
    times = []
    rb_calls_total = 0
    rb_ms_total = 0.0
    for _ in range(iters):
        bridge.call({"op": "events", "taskId": task, "agentId": AGENT,
                     "data": mk_events(1, BASE), "reload": True})
        bridge.call({"op": "profile", "enable": True, "reset": True})
        req = {"op": "compact", "taskId": task, "agentId": AGENT}
        if at is not None:
            req["at"] = at
        t0 = time.perf_counter()
        r = bridge.call(req)
        times.append((time.perf_counter() - t0) * 1000.0)
        assert r.get("ok"), r
        rep = json.loads(bridge.call({"op": "profile"})["profile"])
        stages = {k.strip(): v for k, v in rep.items()}
        rb = stages.get("rebuild", {"calls": 0, "elapsedMs": 0})
        rb_calls_total += rb["calls"]
        rb_ms_total += rb["elapsedMs"]
    avg = sum(times) / len(times)
    p50 = sorted(times)[len(times) // 2]
    per = rb_ms_total / max(rb_calls_total, 1)
    print(f"  [{label:14s}] avg={avg:7.2f}ms  p50={p50:7.2f}ms  "
          f"rebuild {rb_calls_total} calls {rb_ms_total:6.1f}ms "
          f"({per:5.2f}ms/call)")


def main() -> None:
    bridge = BridgeLong()
    try:
        run_case(bridge, "full (no at)", "b5-full", None)
        run_case(bridge, "at split 5k", "b5-at", "agent:t#5000")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
