#!/usr/bin/env python3
"""LoomDB micro-benchmark: 500 事件盒子的关键路径耗时。

运行：
    cd /root/moonbitLoomDB
    moon build cmd/bridge --target native --release
    python3 scripts/benchmark.py
"""
from __future__ import annotations

import os
import shutil
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
from loomdb import LoomBox  # noqa: E402

ROOT = REPO / ".loombox_bench"
N = 200


def bench(name: str, fn, loops: int = 1) -> float:
    t0 = time.perf_counter()
    for _ in range(loops):
        fn()
    t1 = time.perf_counter()
    ms = (t1 - t0) * 1000
    if loops > 1:
        print(f"  {name:30s}  {ms:8.2f}ms total  {ms / loops:8.2f}ms/loop")
    else:
        print(f"  {name:30s}  {ms:8.2f}ms")
    return ms


def main() -> int:
    shutil.rmtree(ROOT, ignore_errors=True)
    print(f"\n=== LoomDB micro-benchmark ({N} facts) ===")

    # --- create + append ---
    t0 = time.perf_counter()
    box = LoomBox.create("bench-issue", agent="agent:bench", root=ROOT)
    for i in range(1, N + 1):
        box.fact("repo", f"key{i:04d}", f"val{i}", source="agent:bench")
    append_ms = (time.perf_counter() - t0) * 1000
    print(f"\n  append {N} facts:  {append_ms:8.2f}ms  ({N * 1000 / max(append_ms, 0.001):.0f} ops/s)")

    # --- read path benchmarks ---
    bench("context()", lambda: box.context(), loops=20)
    bench("state_hash()", lambda: box.state_hash(), loops=50)
    bench("timeline()", lambda: box.timeline(), loops=20)
    bench("causal()", lambda: box.causal(), loops=20)
    bench("health()", lambda: box.health(), loops=20)

    # --- merge benchmark ---
    box2 = LoomBox.create("bench-issue-b", agent="agent:other", root=ROOT)
    for i in range(1, N + 1):
        box2.fact("repo", f"other{i:04d}", f"val{i}", source="agent:other")

    bench(f"merge_to_box({N}+{N})", lambda: box.merge(box2))

    # --- scale test ---
    print("\n  --- scale test: sequential opens ---")
    box_new = LoomBox.open("bench-issue", agent="agent:bench", root=ROOT)
    bench("fresh open + state_hash()", lambda: box_new.state_hash(), loops=10)
    bench("fresh open + context()", lambda: box_new.context(), loops=10)

    # --- cache behavior ---
    print("\n  --- cold cache vs warm ---")
    # Cold: start new bridge process by opening a fresh LoomBox instance
    shutil.rmtree(ROOT, ignore_errors=True)
    warmup = LoomBox.create("warmup", agent="agent:w", root=ROOT)
    for i in range(100):
        warmup.fact("x", f"k{i}", f"v{i}")
    bench("small-100: context()", lambda: warmup.context(), loops=10)
    bench("small-100: state_hash()", lambda: warmup.state_hash(), loops=10)

    print("\n=== bench done ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
