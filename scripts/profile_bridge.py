#!/usr/bin/env python3
"""LoomDB bridge 内部耗时分析：每一步到底花多少时间。"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
ROOT = REPO / ".loomdb_prof"
N = 200


def main() -> int:
    shutil.rmtree(ROOT, ignore_errors=True)
    ROOT.mkdir(parents=True, exist_ok=True)

    # 1. 造 events.jsonl
    events_path = ROOT / "events.jsonl"
    lines = []
    for i in range(1, N + 1):
        evt = {
            "id": f"agent:bench#{i}",
            "author": "agent:bench",
            "clock": i,
            "kind": {
                "type": "FactSet",
                "subject": "repo",
                "predicate": f"key{i:04d}",
                "object": f"val{i}",
            },
        }
        lines.append(json.dumps(evt))
    events_jsonl = "\n".join(lines) + "\n"
    events_path.write_text(events_jsonl)
    event_count = N

    # 2. 分别跑几次不同 op，测 subprocess 本身的开销 + 内部
    bridge = REPO / "dist" / "loombox-bridge"
    assert bridge.exists(), "需要先编译 bridge"

    def run_bridge(payload: dict, warmup: int = 3) -> tuple[float, float]:
        # warmup + timed runs
        for _ in range(warmup):
            subprocess.run(
                [str(bridge), json.dumps(payload)], capture_output=True, text=True, check=False
            )
        t0 = time.perf_counter()
        for _ in range(10):
            proc = subprocess.run(
                [str(bridge), json.dumps(payload)], capture_output=True, text=True, check=False
            )
        t1 = time.perf_counter()
        avg_ms = (t1 - t0) / 10 * 1000
        return avg_ms, proc.returncode

    # payload 大小估算
    data = events_path.read_text()
    print(f"event_count={event_count}, data_bytes={len(data)}, data_MB={len(data)/1024:.1f}")

    # 不同 op 的耗时
    print(f"\n  {'op':<16s} {'avg_ms/call':>10s}")
    print("  " + "-" * 30)

    for op in ["events", "context", "state_hash", "timeline", "health", "causal"]:
        avg_ms, rc = run_bridge({"op": op, "taskId": "bench", "agentId": "agent:x", "data": data})
        print(f"  {op:<16s} {avg_ms:10.2f}ms  (rc={rc})")

    # subprocess 本身的开销（传零 data，create_box 直接返回）
    avg_ms, rc = run_bridge({"op": "events", "taskId": "bench", "agentId": "agent:x", "data": ""})
    print(f"  events (empty)   {avg_ms:10.2f}ms  ← subprocess + create_box 开销")

    # 估算 rebuild 成本
    print(f"\n  估算: 纯 spawn+argv+exit ≈ {avg_ms:.1f}ms")
    events_avg, _ = run_bridge({"op": "events", "taskId": "bench", "agentId": "agent:x", "data": data})
    pure_rebuild_ms = events_avg - avg_ms
    print(f"  估算: rebuild + export ≈ {pure_rebuild_ms:.1f}ms")
    print(f"  估算: 每个 event ≈ {pure_rebuild_ms / N * 1000:.1f}µs")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
