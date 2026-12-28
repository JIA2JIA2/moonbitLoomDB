#!/usr/bin/env python3
"""多 Agent 协作演示：Planner + Executor 共享 LoomDB 盒子。

三个场景：
  1. 协作链 — Planner 规划 → Executor 执行 → Planner 看到 Executor 写的观测
  2. Lamport 冲突 — 两个 Agent 并发写同一 fact，按时钟裁决
  3. CRDT 合并 — 两个盒子各自演化 → merge 后双方哈希一致

运行：
    cd /root/moonbitLoomDB
    python3 scripts/multi_agent_demo.py
"""

from __future__ import annotations

import json
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "platform" / "sdk" / "python"))

from loomdb import LoomBox  # noqa: E402

ROOT = Path(__file__).resolve().parents[1] / ".loombox_demo"


def sep(title: str) -> None:
    print(f"\n{'=' * 64}")
    print(f"  {title}")
    print("=" * 64)


FAILURES: list[str] = []


def ok(label: str, cond: bool, detail: str = "") -> None:
    mark = "✅" if cond else "❌"
    print(f"  {mark} {label}" + (f"  —  {detail}" if detail else ""))
    if not cond:
        FAILURES.append(label)


def hash_eq(a: LoomBox, b: LoomBox) -> bool:
    return a.state_hash() == b.state_hash()


# ---------------------------------------------------------------------------
# 场景 1: 协作链
# ---------------------------------------------------------------------------

def scene_collab() -> None:
    sep("场景 1: 协作链 — Planner 规划 → Executor 执行")

    task = "demo-issue-42"
    shutil.rmtree(ROOT / task, ignore_errors=True)

    planner = LoomBox.create(task, agent="agent:planner", root=ROOT)
    executor = LoomBox.open(task, agent="agent:executor", root=ROOT)

    # —— Planner 开工 ——
    planner.set("status", "in_progress")
    planner.set("owner", "agent:executor")
    planner.fact("repo", "tool", "pnpm", source="agent:planner")
    planner.decide(
        question="build tool?",
        choice="pnpm",
        rationale="fast install, tight lockfile",
        supersedes=None,
        depends_on=["repo#tool"],
    )
    planner.set("priority", "P1")
    planner.fact("repo", "coverage_target", "85")

    h_planner = planner.state_hash()
    ok("Planner stateHash 稳定（写入后不变）", h_planner == planner.state_hash(), h_planner[:20])
    print(f"  Planner stateHash: {h_planner[:32]}…")

    # —— Executor 开工，看到 Planner 写的东西 ——
    ctx_exec = executor.context()
    ok("Executor 能看到 Planner 的 fact",
       any(f["subject"] == "repo" and f["predicate"] == "tool" for f in ctx_exec.get("facts", [])))
    ok("Executor 能看到 Planner 的 decision",
       len(ctx_exec.get("decisions", [])) >= 1)
    ok("Executor 能看到 Planner 设的 owner",
       ctx_exec.get("owner") == "agent:executor")

    # —— Executor 执行 ——
    executor.observe("pnpm-install", "pass", "added 312 packages in 12s")
    executor.artifact("lockfile", "pnpm-lock.yaml", "sha256:lockabc")
    executor.observe("pytest", "pass", "64 passed in 2.1s")
    executor.fact("repo", "coverage_actual", "87", source="agent:executor")
    executor.set("status", "done")

    # —— Planner 重开盒子，看到 Executor 的产出 ——
    planner2 = LoomBox.open(task, agent="agent:planner", root=ROOT)
    ctx_p2 = planner2.context()
    ok("Planner 重开能看到 Executor 的 observation",
       len(ctx_p2.get("observations", [])) >= 2,
       f"{len(ctx_p2.get('observations', []))} 条")
    ok("Planner 能看到 Executor 写的 coverage fact",
       any(f["subject"] == "repo" and f["predicate"] == "coverage_actual" for f in ctx_p2.get("facts", [])))
    ok("Planner 看到 status=done", ctx_p2.get("status") == "done")

    # why 追踪 task field 的源头事件（chain[0].id 是根源）
    why = planner2.why("status")
    chain = why.get("chain", [])
    root_id = chain[0]["id"] if chain else ""
    ok("why('status') 能追踪到源头事件",
       root_id != "",
       f"chain[0].id={root_id}")

    # timeline 按 clock（Lamport）有序
    timeline = planner2.timeline()
    clocks = [e["clock"] for e in timeline]
    ok("timeline 按 clock（Lamport）严格递增",
       clocks == sorted(clocks) and len(clocks) == len(set(clocks)),
       f"{len(clocks)} 事件")

    # health 三类计数
    health = planner2.health()
    ok("health: 矛盾事实 = 0", health.get("contradictions", 0) == 0)
    ok("health: 过期决策 = 0", health.get("staleDecisions", 0) == 0)
    ok("health: 未关联观测 = 0", health.get("unlinkedObservations", 0) == 0)
    print(f"  health: contradictions=0 staleDecisions=0 unlinkedObservations=0")


# ---------------------------------------------------------------------------
# 场景 2: Lamport 冲突
# ---------------------------------------------------------------------------

def scene_conflict() -> None:
    sep("场景 2: Lamport 冲突 — 同 key 两 Agent 各写一次")

    task = "demo-conflict"
    shutil.rmtree(ROOT / task, ignore_errors=True)

    planner = LoomBox.create(task, agent="agent:planner", root=ROOT)
    planner.fact("repo", "tool", "npm", source="agent:planner")

    executor = LoomBox.open(task, agent="agent:executor", root=ROOT)
    executor.fact("repo", "tool", "pnpm", source="agent:executor")

    ctx_exec = executor.context()
    cur_obj = next(
        (f["object"] for f in ctx_exec.get("facts", [])
         if f["subject"] == "repo" and f["predicate"] == "tool"),
        None,
    )
    ok("Executor 追加 pnpm 后自己看到 repo#tool=pnpm（最后一次写）", cur_obj == "pnpm")

    # merge —— 高 Lamport 的胜出（Executor clock=2 覆盖 Planner clock=1）
    planner.merge(executor)
    ctx_merged = planner.context()
    final_obj = next(
        (f["object"] for f in ctx_merged.get("facts", [])
         if f["subject"] == "repo" and f["predicate"] == "tool"),
        None,
    )
    ok("merge 后 repo#tool = pnpm（lamport 更高者胜出）", final_obj == "pnpm",
       f"实际值: {final_obj}")

    h_a = planner.state_hash()
    h_b = executor.state_hash()
    ok("merge 后双方哈希一致（三路合并）", h_a == h_b,
       f"hash={h_a[:32]}…")


# ---------------------------------------------------------------------------
# 场景 3: 三路合并 + CRDT
# ---------------------------------------------------------------------------

def scene_crdt_merge() -> None:
    sep("场景 3: 三路合并 — 两盒子各自演化 → merge 后哈希一致")

    base_task = "demo-crdt-base"
    a_task = "demo-crdt-a"
    b_task = "demo-crdt-b"
    for t in (base_task, a_task, b_task):
        shutil.rmtree(ROOT / t, ignore_errors=True)

    # base 盒子（事实 + 决策 + task field）
    base = LoomBox.create(base_task, agent="agent:planner", root=ROOT)
    base.fact("repo", "lang", "typescript")
    base.fact("repo", "framework", "react")
    base.decide("build tool?", "pnpm", "fast", depends_on=["repo#lang"])
    base.set("priority", "P1")

    # A Agent fork：save_events 文件拷贝（merge 时 task kind 事件自动 rewrite 归 A）
    box_a = LoomBox.create(a_task, agent="agent:executor", root=ROOT)
    box_a.store.save_events(a_task, base.events())
    box_a.merge(base)  # merge_to_box 自动 rewrite task kind 归 a_task

    box_a.fact("repo", "coverage_target", "80")
    box_a.observe("pnpm-install", "pass", "ok")
    box_a.fact("repo", "framework", "vue")  # LWW 覆盖 react

    # B Agent fork 同理
    box_b = LoomBox.create(b_task, agent="agent:reviewer", root=ROOT)
    box_b.store.save_events(b_task, base.events())
    box_b.merge(base)

    box_b.set("status", "blocked")  # task kind 事件，merge 时自动 rewrite 归 A
    box_b.fact("api", "rate_limit", "100/min")
    box_b.artifact("openapi", "spec.yaml", "sha256:openapi123")

    ok("A/B 各自演化，哈希不同",
       box_a.state_hash() != box_b.state_hash())

    # 跨 taskId merge：merge_to_box 自动 rewrite task kind 归 A
    box_a.merge(box_b)
    h_a = box_a.state_hash()
    # box_b 本身没变（merge 只更新目标盒子），所以不应该和 h_a 一样。
    # 正确的收敛验证：merge 是幂等的 — 再 merge 一次 box_b，哈希不变。
    box_a.merge(box_b)
    h_a2 = box_a.state_hash()
    ok("merge 幂等：再 merge box_b 一次哈希不变（CRDT 收敛）", h_a == h_a2,
       f"hash={h_a[:32]}…")

    ctx_a = box_a.context()

    # A 的 LWW 覆盖生效
    fw = next(
        (f["object"] for f in ctx_a.get("facts", [])
         if f["subject"] == "repo" and f["predicate"] == "framework"),
        None,
    )
    ok("A 写的 framework=vue 保留（LWW 覆盖 react）", fw == "vue")

    # B 的 task kind (status=blocked) 被 rewrite 归 A，merge 后正确显示
    ok("B 写的 status=blocked 保留（task kind 被 rewrite 归 A）",
       ctx_a.get("status") == "blocked")

    # B 的 artifact 合并进来
    ok("B 写的 artifact(openapi) 合并进来",
       any(a["name"] == "openapi" for a in ctx_a.get("artifacts", [])))

    # 因果图 edges（decision → fact 依赖链）
    causal = box_a.causal()
    ok("因果图有 edges（decision dependsOn fact）", len(causal) > 0,
       f"{len(causal)} edges")

    # timeline 去重 + 有序
    timeline = box_a.timeline()
    ok("merge 后 timeline 无重复事件（并集去重）",
       len({e["eventId"] for e in timeline}) == len(timeline))
    ok("merge 后 timeline 按 clock（Lamport）有序",
       [e["clock"] for e in timeline] == sorted(e["clock"] for e in timeline))


# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------

def main() -> int:
    shutil.rmtree(ROOT, ignore_errors=True)
    ROOT.mkdir(parents=True, exist_ok=True)

    try:
        scene_collab()
        scene_conflict()
        scene_crdt_merge()
    except Exception as exc:
        print(f"\n❌ 异常: {exc}")
        import traceback
        traceback.print_exc()
        return 1
    finally:
        shutil.rmtree(ROOT, ignore_errors=True)

    print(f"\n{'=' * 64}")
    if FAILURES:
        print(f"  ❌ {len(FAILURES)} 个断言失败: {'; '.join(FAILURES)}")
        print(f"{'=' * 64}")
        return 1
    print("  全部通过 ✅")
    print(f"{'=' * 64}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
