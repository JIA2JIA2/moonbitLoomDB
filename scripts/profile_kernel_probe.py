#!/usr/bin/env python3
"""内核级 profiler 探针：LOOMBOX_PROFILE=1 下 rebuild/canonical/index 各阶段实证。

场景：
  1. gate 关闭（bridge 进程无 LOOMBOX_PROFILE）→ profile op 返回空 {}
  2. 逐条 append 200 facts：canonical/sha256 重算累计占 bridge CPU 比例
     —— 量化 O(n²) 根因（内核每次 apply 响应强制 stateHash）
  3. fresh open 10k 盒 + context：rebuild + index.build 阶段耗时
  4. 幂等 merge 10k+10k：rebuild 累计（嵌套口径）
  5. profile reset 清零

CPU 口径：getrusage CHILDREN 差分（box.close 回收 bridge 后才计入——
单元制，与 perf_gate.py 同范式）。
"""
from __future__ import annotations

import json
import os
import resource
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

BRIDGE = REPO / "dist" / "loombox-bridge"
ROOT = REPO / ".loombox_prof_kernel"
N_SMALL = 200
N_BIG = 10_000

passed = True


def check(name: str, cond: bool, detail: str = "") -> bool:
    global passed
    if not cond:
        passed = False
    status = "ok" if cond else "FAIL"
    print(f"  [{status}] {name}" + (f" — {detail}" if detail else ""))
    return cond


def children_cpu() -> float:
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (r.ru_utime + r.ru_stime) * 1000


def pct(part: float, total: float) -> str:
    return f"{part / total * 100:.0f}%" if total > 0 else "n/a"


def stage(meta: dict, name: str) -> dict:
    return meta.get(name, {"calls": 0, "elapsedMs": 0})


def main() -> int:
    shutil.rmtree(ROOT, ignore_errors=True)
    print(f"\n=== kernel profile probe (LOOMBOX_PROFILE gate) ===")

    # ── 场景 1：gate 关闭（env 副本剔除 gate 变量，one-shot bridge）──
    env_off = {k: v for k, v in os.environ.items() if k != "LOOMBOX_PROFILE"}
    proc = subprocess.run(
        [str(BRIDGE), json.dumps({"op": "profile"})], capture_output=True, text=True, env=env_off
    )
    report_off = json.loads(proc.stdout)["profile"] if proc.returncode == 0 else "?"
    check("gate off: profile op returns {}", report_off == "{}", f"got {report_off[:40]}")

    # ── 开启 gate（SDK spawn 的 bridge 继承父进程 env；bridge main 注入
    # 读 LOOMBOX_PROFILE——内核本身无 env 依赖，wasm/js 产物依赖面不变）──
    os.environ["LOOMBOX_PROFILE"] = "1"
    from loomdb import LoomBox  # noqa: E402

    # ── 场景 2：逐条 append 200 facts（O(n²) 根因量化）──
    root2 = ROOT / "append"
    root2.mkdir(parents=True)
    box = LoomBox.create("probe-append", agent="agent:p", root=root2)

    # ── 场景 2：逐条 append 200 facts——A/B 双模式（P2-4 stateHash 延迟化）──
    print(f"\n--- per-op append {N_SMALL} facts (A/B: omitStateHash) ---")

    # 2a：SDK 默认写路径（omitStateHash=true）——内核跳过 canonical/sha256
    t0 = time.perf_counter()
    for i in range(1, N_SMALL + 1):
        box.fact("repo", f"key{i:04d}", f"val{i}", source="agent:p")
    wall_omit = (time.perf_counter() - t0) * 1000
    meta_omit = box.profile(reset=True)  # 先读后关：close 触发 respawn 会换新进程（累计表清零）
    can_omit = stage(meta_omit, "canonical")
    sha_omit = stage(meta_omit, "sha256")
    print(
        f"  [omit]   wall={wall_omit:7.1f}ms ({N_SMALL * 1000 / wall_omit:5.0f} ops/s)"
        f" | canonical calls={can_omit['calls']} sha256 calls={sha_omit['calls']}"
    )
    check(
        "omit: kernel skips canonical/sha256 per write (real hit, not just throughput)",
        can_omit["calls"] == 0 and sha_omit["calls"] == 0,
        f"can={can_omit['calls']} sha={sha_omit['calls']}",
    )

    # 2b：旧客户端模拟（不带 omitStateHash 字段）——bridge 仍每写重算并回传
    box_leg = LoomBox.create("probe-legacy", agent="agent:p", root=root2)
    snap_clock = 0
    for i in range(1, N_SMALL + 1):
        r = box_leg.bridge.call(
            {
                "op": "apply",
                "taskId": box_leg.task,
                "agentId": box_leg.agent,
                "data": "",
                "ops": [
                    {
                        "op": "put_fact",
                        "subject": "repo",
                        "predicate": f"old{i:04d}",
                        "object": f"val{i}",
                        "source": "agent:p",
                    }
                ],
                "protocolVersion": 4,
                "lastSnapshotClock": snap_clock,
            }
        )
        snap_clock = r.get("snapshotClock", snap_clock)
    meta_legacy = box_leg.profile(reset=True)
    can_legacy = stage(meta_legacy, "canonical")
    print(f"  [legacy] canonical calls={can_legacy['calls']} (compat: bridge still computes)")
    check(
        "legacy (no omit field): canonical recomputed per write (behavior unchanged)",
        can_legacy["calls"] == N_SMALL,
        f"calls={can_legacy['calls']}",
    )

    box.bridge.close()
    box_leg.bridge.close()

    # ── 场景 3：fresh open 10k 盒（batch 预建）+ context ──
    print(f"\n--- fresh open {N_BIG}-event box (rebuild + index.build) ---")
    root3 = ROOT / "big"
    root3.mkdir(parents=True)
    boxa = LoomBox.create("probe-big-a", agent="agent:p", root=root3)
    ops = [
        {"op": "put_fact", "subject": "repo", "predicate": f"key{i:06d}", "object": f"v{i}", "source": "agent:p"}
        for i in range(1, N_BIG + 1)
    ]
    boxa.apply(ops)
    boxa.bridge.close()
    index_path = root3 / "probe-big-a" / "box.index"
    if index_path.exists():
        index_path.unlink()  # 强制走惰性构建路径（注入路径单列 index.import 阶段）
    boxb = LoomBox.open("probe-big-a", agent="agent:p", root=root3)
    boxb.context()  # context 不走 search_index（直接 fact_views）——仅触发 rebuild
    _ = boxb.state_hash()
    # dump_search_index → export_search_index → search_index() 惰性构建
    # （真实触发点：search 查询 / 索引固化；context 主路径不依赖该索引）
    boxb.bridge.call({"op": "dump_search_index", "taskId": boxb.task, "agentId": boxb.agent})
    meta3 = boxb.profile(reset=True)  # 先读后关（同上）
    boxb.bridge.close()
    reb = stage(meta3, "rebuild")
    idx = stage(meta3, "index.build")
    print(
        f"  rebuild calls={reb['calls']} elapsed={reb['elapsedMs']}ms"
        f" | index.build calls={idx['calls']} elapsed={idx['elapsedMs']}ms"
    )
    check("rebuild recorded on fresh open", reb["calls"] >= 1 and reb["elapsedMs"] >= 0, f"{reb}")
    check("index.build recorded after dump", idx["calls"] >= 1, f"{idx}")

    # ── 场景 4：幂等 merge 10k+10k ──
    print(f"\n--- idempotent merge {N_BIG}+{N_BIG} ---")
    boxb2 = LoomBox.open("probe-big-a", agent="agent:p", root=root3)
    boxb2.apply(ops)  # 对盒同 key 空间 → merge 幂等无新增
    meta4 = boxb2.profile()  # 先读后关（同上）
    # boxb2 保持打开，场景 5 的 reset 验证需同一进程累计态
    reb4 = stage(meta4, "rebuild")
    print(f"  rebuild calls={reb4['calls']} elapsed={reb4['elapsedMs']}ms")
    check("rebuild accumulated across ops in same bridge process", reb4["calls"] >= 1, f"{reb4}")

    # ── 场景 5：reset 清零 ──
    meta5 = boxb2.profile(reset=True)  # 读到场景 4 累计，随后清零
    check("profile reset clears stages (read-then-clear)", meta5 != {} and boxb2.profile() == {}, f"read={len(meta5)} stages")
    boxb2.bridge.close()

    print(f"\n=== probe {'ALL PASS' if passed else 'FAILED'} ===")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
