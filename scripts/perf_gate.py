#!/usr/bin/env python3
"""性能基线 CI 门禁：阈值判定 + 趋势对比。

形态：挂聚合链（scripts/run_all_tests.sh「perf gate」套件）——远程 ci.yml 的
GitHub 共享 runner 性能噪声不可控（runner 规格不一），门禁锚定本机标定基线。

== CPU 口径（负载抗噪的核心设计）==
本机是共享开发机（多用户），后台任务会把 1min load 推到 nproc 的 1.5-2 倍。
标定实证（load 6.0 / nproc 3）：同一操作 wall time 漂移 2.4×（26.66→64.23ms），
而 CPU time 仅 ±13%（8.34→10.88ms）——负载污染的是调度延迟，不是 CPU 消耗。
故门禁指标统一用 **CPU ms**（resource.getrusage self+children 差分），
wall 只作参考显示。

children CPU 只有在子进程被回收后才计入 getrusage——长驻 bridge 进程
close 前的 CPU 不可见（探针实证 child=0）。因此所有指标走**单元口径**：
每轮 = 完整生命周期（open/create → 操作 → close 回收 bridge），差分完整。

指标集（~9s 总耗）：
  smoke_200    context / state_hash / timeline：单元 = open 盒 + op×5 + close，
               CPU ÷ 5（摊销加载；盒为预建的 200 事件纯读盘面）
  merge_200    单元 = open(m+a+b 三盒) + merge×2（预建已消化首次，恒幂等）
               + close×3；3 轮 median
  cold_1k      fresh_open：单元 = open + state_hash + close（新 bridge 进程
               全链 spawn+读盘+load+hash）；5 轮 min
  scale_10k    batch_apply：单元 = create + apply 10k（v2 批量 50 ops/批）
               + close；append_perop_1k：单元 = create + 逐条 fact 1k + close
               （O(n²) 回归检测——omitStateHash 修复后 ~0.5s/轮，若改回
               每写重算单轮爆到 ~8s 必 FAIL）；context / state_hash：同 200
               口径（10k 盒）；merge_10k：同 merge_200（gate-10k-m =
               post-merge 20k 盒）；fresh_open_20k：同 cold_1k（20k 盒）

IO 等待不计 CPU——盘面/磁盘慢化不可见，由 p0_acceptance 的写盘 wall 指标兜底。

阈值：gate = baseline × 1.5 + floor（read 5 / merge 25 / open 50 / batch 0 ms）。
CPU 口径噪声 ±13% 实测，1.5× + floor 能抓 ≥1.5× 显著回归；<50% 渐进劣化靠
--record 趋势历史人工复核。merge 口径为幂等 merge（与 p0_acceptance 的
10k=100ms 口径一致）。

负载守卫：CPU 口径已在 1.7-1.9× nproc 饱和负载下实证稳定（±13%），守卫只为
极端饱和（load > 3×nproc，缓存争抢可能放大波动）兜底 SKIP（exit 0 + WARN）。

运行：
    python3 scripts/perf_gate.py                    # 门禁判定（聚合链模式）
    python3 scripts/perf_gate.py --update-baseline  # 重标定基线（5 轮取最优）
    python3 scripts/perf_gate.py --record           # 判定 + 追加 perf_history.jsonl
"""
from __future__ import annotations

import argparse
import json
import os
import platform
import resource
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
from loomdb import LoomBox  # noqa: E402

BASELINE_PATH = REPO / "scripts" / "perf_baseline.json"
HISTORY_PATH = REPO / "scripts" / "perf_history.jsonl"

GATE_RATIO = 1.5
# 指标类别 → 绝对余量（ms）：小毫秒级指标对缓存争抢敏感，纯比例阈值易误杀。
FLOOR_MS = {"read": 5.0, "merge": 25.0, "open": 50.0, "batch": 0.0}

# 聚合口径分层：
#   read/merge → median（CPU 残余波动 ±13% 双侧对称，分布中心稳健）
#   open       → min（spawn 冷启动一次性成本，min 代表真实能力；p0 验收同口径）
#   batch      → 单轮（秒级大指标，1.5× 阈值噪声余量足够）
AGG: dict[str, str] = {"read": "median", "merge": "median", "open": "min", "batch": "single"}
LOOPS: dict[str, int] = {"read": 5, "merge": 3, "open": 5, "batch": 1}
READ_INNER = 5  # 读路径单元内 op 次数（CPU ÷ 5 摊销 open 加载）
BASELINE_ROUNDS = 5

# 指标 → 类别（决定阈值绝对余量）
KIND: dict[str, str] = {
    "context_200": "read",
    "state_hash_200": "read",
    "timeline_200": "read",
    "merge_200_idem": "merge",
    "fresh_open_1k": "open",
    "batch_apply_10k": "batch",
    "append_perop_1k": "batch",
    "context_10k": "read",
    "state_hash_10k": "read",
    "merge_10k_idem": "merge",
    "fresh_open_20k": "open",
}


def kill_orphans_settle() -> None:
    """清孤儿 bridge + settle（p0_acceptance 同范式；CPU 口径下残余影响小，
    仍保留以防极端堆积）。"""
    subprocess.run(
        ["sh", "-c",
         "for pid in $(pgrep -x bridge.exe; pgrep -x loombox-bridge); do kill -9 $pid 2>/dev/null; done; sleep 2"],
        check=False,
    )


def cpu_now() -> float:
    """self + children 累计 CPU（ms）。children 只含已回收子进程——单元
    口径下每轮 close() 回收 bridge，差分才完整（长驻进程 CPU 在 close
    前对 getrusage 不可见，标定探针实证 child=0）。"""
    r = resource.getrusage(resource.RUSAGE_SELF)
    c = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (r.ru_utime + r.ru_stime + c.ru_utime + c.ru_stime) * 1000


def agg_vals(vals: list[float], agg: str) -> float:
    if agg == "min" or len(vals) == 1:
        return min(vals)
    vals = sorted(vals)
    n = len(vals)
    mid = n // 2
    return vals[mid] if n % 2 else (vals[mid - 1] + vals[mid]) / 2


def measure_unit(fn, kind: str) -> float:
    """单元口径：每轮 fn() 须完整「开盒 → 操作 → close 回收 bridge」，
    CPU 差分后按该类别的聚合口径归约（ms）。"""
    vals: list[float] = []
    for _ in range(LOOPS[kind]):
        c0 = cpu_now()
        fn()
        vals.append(cpu_now() - c0)
    return agg_vals(vals, AGG[kind])


def make_ops(prefix: str, n: int) -> list[dict[str, str]]:
    return [
        {
            "op": "put_fact",
            "subject": "repo",
            "predicate": f"{prefix}{i:06d}",
            "object": f"val{i}",
            "source": "agent:other" if prefix == "other" else "agent:gate",
        }
        for i in range(1, n + 1)
    ]


def open_box(root: Path, task: str) -> LoomBox:
    return LoomBox.open(task, root=root)


def read_unit_cpu(root: Path, task: str, attr: str) -> float:
    """读路径单元：open + op×READ_INNER + close，返回整轮 CPU（ms）。"""
    c0 = cpu_now()
    b = open_box(root, task)
    for _ in range(READ_INNER):
        getattr(b, attr)()
    b.bridge.close()
    return cpu_now() - c0


def merge_unit(root: Path, m_task: str, a_task: str, b_task: str) -> None:
    """merge 幂等单元：open 三盒 + merge×2（预建已消化首次）+ close×3。"""
    mb = open_box(root, m_task)
    ab = open_box(root, a_task)
    bb = open_box(root, b_task)
    mb.merge(ab)
    mb.merge(bb)
    mb.bridge.close()
    ab.bridge.close()
    bb.bridge.close()


def fresh_open_unit(root: Path, task: str) -> None:
    """冷启动单元：open + state_hash + close（新 bridge 进程全链）。"""
    b = open_box(root, task)
    b.state_hash()
    b.bridge.close()


def collect(root: Path) -> dict[str, float]:
    """一次全指标采集（~9s，CPU 口径）。"""
    m: dict[str, float] = {}

    # --- 预建 200 段：纯读盘面 gate-200 + 对盒 b + merge 消化盒 m ---
    box = LoomBox.create("gate-200", agent="agent:gate", root=root)
    for i in range(1, 201):
        box.fact("repo", f"key{i:04d}", f"val{i}", source="agent:gate")
    box2 = LoomBox.create("gate-200-b", agent="agent:other", root=root)
    box2.apply(make_ops("other", 200))
    mbox = LoomBox.create("gate-200-m", agent="agent:gate", root=root)
    mbox.merge(box)  # 消化首次 merge（含写盘/事件回传）→ 单元轮恒幂等
    mbox.merge(box2)
    box.bridge.close()
    box2.bridge.close()
    mbox.bridge.close()

    # --- smoke 200 读路径 ---
    for attr, key in (("context", "context_200"), ("state_hash", "state_hash_200"), ("timeline", "timeline_200")):
        vals = [read_unit_cpu(root, "gate-200", attr) for _ in range(LOOPS["read"])]
        m[key] = agg_vals(vals, AGG["read"]) / READ_INNER

    m["merge_200_idem"] = measure_unit(
        lambda: merge_unit(root, "gate-200-m", "gate-200", "gate-200-b"), "merge"
    )

    # --- cold 1k ---
    b1k = LoomBox.create("gate-1k", agent="agent:gate", root=root)
    b1k.apply(make_ops("key", 1_000))
    b1k.bridge.close()
    m["fresh_open_1k"] = measure_unit(lambda: fresh_open_unit(root, "gate-1k"), "open")

    # --- scale 10k：batch_apply 指标 = create + apply + close 单元 ---
    def batch_10k() -> None:
        b = LoomBox.create("gate-10k", agent="agent:gate", root=root)
        b.apply(make_ops("key", 10_000))
        b.bridge.close()

    m["batch_apply_10k"] = measure_unit(batch_10k, "batch")

    # P2-4 逐条 append 门禁：O(n²) 已修复（omitStateHash），此指标防回归
    # ——若改回每写重算，单轮从 ~0.5s 爆到 ~8s 必 FAIL
    def perop_append() -> None:
        b = LoomBox.create("gate-perop", agent="agent:gate", root=root)
        for i in range(1, 1_001):
            b.fact("repo", f"pk{i:05d}", f"v{i}", source="agent:gate")
        b.bridge.close()

    m["append_perop_1k"] = measure_unit(perop_append, "batch")

    box10b = LoomBox.create("gate-10k-b", agent="agent:other", root=root)
    box10b.apply(make_ops("other", 10_000))
    mbox10 = LoomBox.create("gate-10k-m", agent="agent:gate", root=root)
    a10 = open_box(root, "gate-10k")
    mbox10.merge(a10)  # 消化首次
    a10.bridge.close()
    mbox10.merge(box10b)  # 消化首次 → 20k 盒
    box10b.bridge.close()
    mbox10.bridge.close()

    # --- 10k 读路径（gate-10k = 10k 事件盘面）---
    for attr, key in (("context", "context_10k"), ("state_hash", "state_hash_10k")):
        vals = [read_unit_cpu(root, "gate-10k", attr) for _ in range(LOOPS["read"])]
        m[key] = agg_vals(vals, AGG["read"]) / READ_INNER

    # --- merge_10k（post-merge 20k 盒，恒幂等）---
    m["merge_10k_idem"] = measure_unit(
        lambda: merge_unit(root, "gate-10k-m", "gate-10k", "gate-10k-b"), "merge"
    )

    # --- fresh_open_20k ---
    m["fresh_open_20k"] = measure_unit(lambda: fresh_open_unit(root, "gate-10k-m"), "open")
    return m


def gate_of(baseline: float, kind: str) -> float:
    return baseline * GATE_RATIO + FLOOR_MS[kind]


def fmt_ms(v: float) -> str:
    return f"{v:.2f}ms" if v < 1000 else f"{v / 1000:.2f}s"


def print_table(rows: list[dict[str, object]]) -> None:
    print(f"  {'metric':<18s} {'now':>9s} {'baseline':>9s} {'gate':>9s} {'delta':>7s}  verdict")
    print("  " + "-" * 64)
    for r in rows:
        print(
            f"  {r['metric']:<18s} {fmt_ms(r['now']):>9s} {fmt_ms(r['baseline']):>9s}"
            f" {fmt_ms(r['gate']):>9s} {r['delta']:>+6.0f}%  {r['verdict']}"
        )


def judge(metrics: dict[str, float], base_doc: dict) -> tuple[bool, list[dict[str, object]]]:
    ok = True
    rows: list[dict[str, object]] = []
    for k, kind in KIND.items():
        now = metrics[k]
        baseline = base_doc["metrics"][k]["baseline"]
        gate = gate_of(baseline, kind)
        verdict = "PASS" if now <= gate else "FAIL"
        if verdict == "FAIL":
            ok = False
        rows.append(
            {
                "metric": k,
                "now": now,
                "baseline": baseline,
                "gate": gate,
                "delta": (now / baseline - 1) * 100 if baseline > 0 else 0.0,
                "verdict": verdict,
            }
        )
    return ok, rows


def load_history() -> list[dict]:
    if not HISTORY_PATH.exists():
        return []
    lines = HISTORY_PATH.read_text().splitlines()
    return [json.loads(line) for line in lines if line.strip()]


def update_baseline() -> int:
    rounds: list[dict[str, float]] = []
    for i in range(BASELINE_ROUNDS):
        if i > 0:
            kill_orphans_settle()
        with tempfile.TemporaryDirectory(prefix="loombox_gate_") as tmp:
            rounds.append(collect(Path(tmp)))
        print(f"  round {i + 1}/{BASELINE_ROUNDS} collected (load={os.getloadavg()[0]:.1f})")
    best = {k: min(r[k] for r in rounds) for k in rounds[0]}
    payload = {
        "meta": {
            "date": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "host": platform.node(),
            "python": platform.python_version(),
            "kernel": platform.release(),
            "load_1min_at_calibration": round(os.getloadavg()[0], 2),
            "note": "本机（聚合链 CI 宿主）标定，5 轮全指标采集取各指标最优；"
            "CPU 口径（getrusage self+children，单元制）；异机运行请 --update-baseline 重标定",
        },
        "metrics": {
            k: {"baseline": round(best[k], 3), "gate": round(gate_of(best[k], KIND[k]), 2), "kind": KIND[k]}
            for k in KIND
        },
    }
    BASELINE_PATH.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n")
    print(f"\nbaseline updated: {BASELINE_PATH} ({BASELINE_ROUNDS} rounds, best-of)")
    print_table(
        [
            {
                "metric": k,
                "now": best[k],
                "baseline": best[k],
                "gate": gate_of(best[k], KIND[k]),
                "delta": 0.0,
                "verdict": "BASE",
            }
            for k in KIND
        ]
    )
    return 0


def run_gate(record: bool, base_doc: dict | None = None) -> int:
    load1 = os.getloadavg()[0]
    nproc = os.cpu_count() or 1
    saturated = load1 > nproc * 3  # CPU 口径 1.7-1.9× nproc 实证 ±13%，3× 才兜底 SKIP
    kill_orphans_settle()
    with tempfile.TemporaryDirectory(prefix="loombox_gate_") as tmp:
        metrics = collect(Path(tmp))
    if base_doc is None:
        base_doc = json.loads(BASELINE_PATH.read_text())
    ok, rows = judge(metrics, base_doc)

    print("\n=== perf gate (CPU ms) ===")
    print(f"  load={load1:.1f} / {nproc} cores" + (" — SATURATED (verdicts unreliable)" if saturated else ""))
    print_table(rows)

    history = load_history()
    if history:
        last = history[-1]
        print(f"\n  trend vs last record ({last['ts'][:19]}, {last['git']}):")
        for k in KIND:
            prev = last["metrics"].get(k)
            if prev and prev > 0:
                print(f"    {k:<18s} {(metrics[k] / prev - 1) * 100:+6.0f}%  ({fmt_ms(prev)} → {fmt_ms(metrics[k])})")

    if record:
        try:
            git_sha = subprocess.run(
                ["git", "rev-parse", "--short", "HEAD"], capture_output=True, text=True, check=True
            ).stdout.strip()
        except Exception:  # noqa: BLE001
            git_sha = "unknown"
        entry = {
            "ts": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "git": git_sha,
            "load_1min": round(load1, 2),
            "metrics": {k: round(v, 3) for k, v in metrics.items()},
        }
        with HISTORY_PATH.open("a", encoding="utf-8") as f:
            f.write(json.dumps(entry, ensure_ascii=False) + "\n")
        print(f"\n  recorded: {HISTORY_PATH} ({len(history) + 1} entries)")

    if saturated:
        print("\n  gate: SKIP (machine saturated — CPU 争抢放大残余波动，判定无效；低负载时段重跑)")
        return 0
    print(f"\n  gate: {'PASS' if ok else 'FAIL'} ({len(rows)} metrics)")
    return 0 if ok else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="LoomDB perf gate (threshold + trend)")
    ap.add_argument("--update-baseline", action="store_true", help="重标定基线（5 轮全指标取最优）")
    ap.add_argument("--record", action="store_true", help="判定后追加 perf_history.jsonl（趋势链）")
    args = ap.parse_args()

    if args.update_baseline:
        return update_baseline()
    if not BASELINE_PATH.exists():
        print(f"baseline missing: {BASELINE_PATH} — run --update-baseline first", file=sys.stderr)
        return 2
    return run_gate(record=args.record)


if __name__ == "__main__":
    sys.exit(main())
