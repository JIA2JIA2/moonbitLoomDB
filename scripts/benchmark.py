#!/usr/bin/env python3
"""LoomDB micro-benchmark: 多规模盒子的关键路径耗时（200 冒烟 / 1k / 10k / 50k 事件）。

运行：
    cd /path/to/moonbitLoomDB
    moon build cmd/bridge --target native --release
    python3 scripts/benchmark.py                 # 全部档位（200/1k/10k/50k）
    python3 scripts/benchmark.py --scale 1k,10k  # 指定档位（逗号分隔）

各档位使用独立 root 子目录（.loombox_bench/n{n}），互不污染。逐条 append（fact()
真实写路径）是 O(n²)——内核每次 apply 响应强制重算 stateHash——超过
PER_OP_APPEND_MAX（10k）的档位默认只测 batch apply（协议 v2 批量写，SDK 自动
50 ops/批），--full-per-op 可强制逐条复现 O(n²) 曲线。fresh open 为每轮新 bridge
进程的冷启动全链（spawn + 读盘 + load + state_hash），3 轮取 min（对齐 p0 验收口径）。
"""
from __future__ import annotations

import argparse
import shutil
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
from loomdb import LoomBox  # noqa: E402

ROOT = REPO / ".loombox_bench"

SCALES: dict[str, int] = {"200": 200, "1k": 1_000, "10k": 10_000, "50k": 50_000}

# 读路径采样轮数随规模缩放（大盒单轮更贵）。
READ_LOOPS: dict[int, dict[str, int]] = {
    200: {"context": 20, "hash": 50, "timeline": 20, "causal": 20, "health": 20},
    1_000: {"context": 10, "hash": 20, "timeline": 5, "causal": 5, "health": 10},
    10_000: {"context": 5, "hash": 10, "timeline": 3, "causal": 3, "health": 5},
    50_000: {"context": 3, "hash": 5, "timeline": 1, "causal": 1, "health": 3},
}

# 逐条 append 当前是 O(n²)：内核每次 apply 响应都强制带 stateHash，写后
# canonical/state_hash 缓存失效 → 每条写全量重算 canonical+sha256
# （cmd/bridge/main.mbt apply 分支，实测 10k 盒 ~11.8ms/fact、外推 50k ~45min）。
# 超过此规模的档位默认只测 batch apply（协议 v2 批量写，50 ops/批），
# --full-per-op 可强制逐条（仅用于复现 O(n²) 曲线）。
PER_OP_APPEND_MAX = 10_000


def bench(name: str, fn, loops: int = 1) -> float:
    t0 = time.perf_counter()
    for _ in range(loops):
        fn()
    t1 = time.perf_counter()
    ms = (t1 - t0) * 1000
    if loops > 1:
        print(f"  {name:34s}  {ms:10.2f}ms total  {ms / loops:9.2f}ms/loop")
    else:
        print(f"  {name:34s}  {ms:10.2f}ms")
    return ms


def bench_fresh_open(root: Path, task: str, agent: str, loops: int = 3) -> float:
    """每轮新 bridge 进程的冷启动全链（spawn + 读盘 + load + state_hash），取 min。"""
    times: list[float] = []
    for _ in range(loops):
        t0 = time.perf_counter()
        box = LoomBox.open(task, agent=agent, root=root)
        box.state_hash()
        times.append((time.perf_counter() - t0) * 1000)
        box.bridge.close()
    print(
        f"  {'fresh open + state_hash()':34s}  min={min(times):8.2f}ms"
        f"  ({', '.join(f'{t:.1f}' for t in times)})  [{loops} rounds]"
    )
    return min(times)


def disk_mb(path: Path) -> float:
    total = sum(f.stat().st_size for f in path.rglob("*") if f.is_file())
    return total / 1024 / 1024


def box2_for(box: LoomBox, root: Path, n: int) -> LoomBox:
    """merge 对盒（bench-issue-b）：与 box-a 同 root，键空间不相交。"""
    return LoomBox.create("bench-issue-b", agent="agent:other", root=root)


def make_ops(prefix: str, n: int, width: int) -> list[dict[str, str]]:
    """put_fact ops（与其它前缀键空间不相交），供批量 apply 生成盒。"""
    return [
        {
            "op": "put_fact",
            "subject": "repo",
            "predicate": f"{prefix}{i:0{width}d}",
            "object": f"val{i}",
            "source": "agent:bench" if prefix == "key" else "agent:other",
        }
        for i in range(1, n + 1)
    ]


def batch_apply(box: LoomBox, label: str, n: int, prefix: str, timed: bool) -> float | None:
    """批量 apply 生成盒（SDK 自动 50 ops/批）。timed=False 时静默生成不计吞吐。"""
    t0 = time.perf_counter()
    box.apply(make_ops(prefix, n, 6))
    ms = (time.perf_counter() - t0) * 1000
    if timed:
        ops_s = n * 1000 / max(ms, 0.001)
        print(f"\n  batch apply {n} ops ({label}):  {ms:8.2f}ms  ({ops_s:.0f} ops/s)")
        return ops_s
    return None


def run_scale(label: str, n: int, per_op: bool) -> dict[str, float]:
    loops = READ_LOOPS[n]
    root = ROOT / f"n{n}"
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    print(f"\n=== LoomDB micro-benchmark [{label}] ({n} facts) ===")
    out: dict[str, float] = {}

    # --- create + append + merge 对盒（box-b 同 root、键空间不相交）---
    box = LoomBox.create("bench-issue", agent="agent:bench", root=root)
    box2 = box2_for(box, root, n)
    if per_op:
        t0 = time.perf_counter()
        for i in range(1, n + 1):
            box.fact("repo", f"key{i:06d}", f"val{i}", source="agent:bench")
        append_ms = (time.perf_counter() - t0) * 1000
        out["append"] = n * 1000 / max(append_ms, 0.001)
        print(f"\n  append {n} facts (per-op):  {append_ms:8.2f}ms  ({out['append']:.0f} ops/s)")
        out["batch"] = batch_apply(box2, "box-b", n, "other", timed=True) or 0.0
    else:
        out["append"] = float("nan")
        print(
            f"\n  append {n} facts (per-op): skipped  (--full-per-op to force;"
            f" O(n²) per-op append, profiled at {PER_OP_APPEND_MAX // 1000}k)"
        )
        out["batch"] = batch_apply(box, "box-a", n, "key", timed=True) or 0.0
        batch_apply(box2, "box-b", n, "other", timed=False)

    # --- read paths ---
    out["context"] = bench("context()", lambda: box.context(), loops=loops["context"]) / loops["context"]
    out["hash"] = bench("state_hash()", lambda: box.state_hash(), loops=loops["hash"]) / loops["hash"]
    out["timeline"] = bench("timeline()", lambda: box.timeline(), loops=loops["timeline"]) / loops["timeline"]
    out["causal"] = bench("causal()", lambda: box.causal(), loops=loops["causal"]) / loops["causal"]
    out["health"] = bench("health()", lambda: box.health(), loops=loops["health"]) / loops["health"]

    out["merge"] = bench(f"merge_to_box({n}+{n})", lambda: box.merge(box2))
    # merge 后 box-a = 2N 事件

    # --- fresh open（冷启动全链，post-merge 2N 盒）---
    print(f"\n  --- fresh open (post-merge {2 * n} events, cold bridge) ---")
    out["fresh_open"] = bench_fresh_open(root, "bench-issue", "agent:bench")

    out["disk_mb"] = disk_mb(root)
    print(f"\n  disk footprint: {out['disk_mb']:.2f} MB")

    box.bridge.close()
    box2.bridge.close()
    return out


def run_smoke_200() -> dict[str, float]:
    """原 200-facts 冒烟档：小盒稳态读性能 + small-100 对照（原样保留）。"""
    n = 200
    root = ROOT / "n200"
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    print(f"\n=== LoomDB micro-benchmark [smoke] ({n} facts) ===")
    out: dict[str, float] = {}

    t0 = time.perf_counter()
    box = LoomBox.create("bench-issue", agent="agent:bench", root=root)
    for i in range(1, n + 1):
        box.fact("repo", f"key{i:04d}", f"val{i}", source="agent:bench")
    append_ms = (time.perf_counter() - t0) * 1000
    out["append"] = n * 1000 / max(append_ms, 0.001)
    print(f"\n  append {n} facts:  {append_ms:8.2f}ms  ({out['append']:.0f} ops/s)")

    out["context"] = bench("context()", lambda: box.context(), loops=20) / 20
    out["hash"] = bench("state_hash()", lambda: box.state_hash(), loops=50) / 50
    out["timeline"] = bench("timeline()", lambda: box.timeline(), loops=20) / 20
    out["causal"] = bench("causal()", lambda: box.causal(), loops=20) / 20
    out["health"] = bench("health()", lambda: box.health(), loops=20) / 20

    box2 = LoomBox.create("bench-issue-b", agent="agent:other", root=root)
    t0 = time.perf_counter()
    box2.apply(make_ops("other", n, 4))
    batch_ms = (time.perf_counter() - t0) * 1000
    out["batch"] = n * 1000 / max(batch_ms, 0.001)
    print(f"\n  batch apply {n} ops (box-b):  {batch_ms:8.2f}ms  ({out['batch']:.0f} ops/s)")

    out["merge"] = bench(f"merge_to_box({n}+{n})", lambda: box.merge(box2))

    print("\n  --- fresh open (post-merge 400 events, cold bridge) ---")
    out["fresh_open"] = bench_fresh_open(root, "bench-issue", "agent:bench", loops=5)

    # --- small-100 对照（cold cache vs warm）---
    print("\n  --- cold cache vs warm (small-100) ---")
    warmup = LoomBox.create("warmup", agent="agent:w", root=root)
    for i in range(100):
        warmup.fact("x", f"k{i}", f"v{i}")
    bench("small-100: context()", lambda: warmup.context(), loops=10)
    bench("small-100: state_hash()", lambda: warmup.state_hash(), loops=10)

    out["disk_mb"] = disk_mb(root)
    box.bridge.close()
    box2.bridge.close()
    warmup.bridge.close()
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="LoomDB multi-scale micro-benchmark")
    ap.add_argument(
        "--scale",
        default="200,1k,10k,50k",
        help="逗号分隔档位：200,1k,10k,50k（默认全部）",
    )
    ap.add_argument(
        "--full-per-op",
        action="store_true",
        help="超过 PER_OP_APPEND_MAX 的档位也逐条 append（O(n²)，50k 需 ~45min）",
    )
    args = ap.parse_args()

    labels = [s.strip() for s in args.scale.split(",") if s.strip()]
    unknown = [s for s in labels if s not in SCALES]
    if unknown:
        print(f"unknown scale(s): {unknown} — valid: {', '.join(SCALES)}", file=sys.stderr)
        return 2

    shutil.rmtree(ROOT, ignore_errors=True)

    results: dict[str, dict[str, float]] = {}
    for label in labels:
        n = SCALES[label]
        if n == 200:
            results[label] = run_smoke_200()
        else:
            per_op = args.full_per_op or n <= PER_OP_APPEND_MAX
            results[label] = run_scale(label, n, per_op=per_op)

    # --- summary ---
    print("\n=== summary ===")
    print(
        f"  {'scale':>6s}  {'append':>10s}  {'batch':>10s}  {'context':>10s}"
        f"  {'hash':>10s}  {'merge':>10s}  {'fresh-open':>12s}  {'disk':>9s}"
    )
    print("  " + "-" * 86)
    for label, r in results.items():
        append = f"{r['append']:>8.0f}/s" if r["append"] == r["append"] else f"{'—':>10s}"
        print(
            f"  {label:>6s}  {append}  {r['batch']:>8.0f}/s"
            f"  {r['context']:>8.2f}ms  {r['hash']:>8.2f}ms  {r['merge']:>8.2f}ms"
            f"  {r['fresh_open']:>10.2f}ms  {r['disk_mb']:>7.2f}MB"
        )

    print("\n=== bench done ===")
    return 0


if __name__ == "__main__":
    sys.exit(main())
