#!/usr/bin/env python3
"""query_across 探针：filter/limit 下推 + 多实例 fresh 自愈（P2-14 冻结变体防御）。

场景：
  1. kind 下推：跨盒 kind=fact 查询（各盒倒排直取后合并）
  2. limit 下推：limit=1 全局截断
  3. fresh 自愈（核心）：SDK 实例 A open 后，独立 SDK 实例 B 写同一盘面
     （外部更新）——A 的 query_across 经 mtime 检测触发 invalidate→reload，
     结果含 B 的写入（无修复时 bridge cache-hit 忽略 data 冻结旧状态，
     daemon 冻结同源变体）
  4. 行为等价：连续两次 query_across 结果一致（cache 省略正确性）
"""
from __future__ import annotations

import shutil
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
from loomdb import LoomBox  # noqa: E402

passed = True


def check(name: str, cond: bool, detail: str = "") -> None:
    global passed
    if not cond:
        passed = False
    print(f"  [{'ok' if cond else 'FAIL'}] {name}" + (f" — {detail}" if detail else ""))


def main() -> int:
    root = Path(tempfile.mkdtemp(prefix="qa_probe_"))
    try:
        # 盒 A：fact×2（alpha）+ decision 1 条；盒 B：fact 1 条（alpha-b）
        a = LoomBox.create("qa-a", agent="agent:a", root=root)
        a.fact("repo", "a1", "alpha one")
        a.fact("repo", "a2", "alpha two")
        a.decide("which way", "beta", "pick beta")

        b = LoomBox.create("qa-b", agent="agent:b", root=root)
        b.fact("repo", "b1", "alpha-b one")

        # ── 场景 1：kind 下推（跨盒 kind=fact）──
        r1 = a.query_across([b], kind="fact")
        hits1 = r1.get("hits", [])
        kinds = {h["kind"] for h in hits1}
        check("1. kind 下推：跨盒 kind=fact 命中 3 条（A2+B1）", len(hits1) == 3 and kinds == {"fact"},
              f"n={len(hits1)} kinds={kinds}")

        # ── 场景 2：limit 下推（全局截断 1 条）──
        r2 = a.query_across([b], kind="fact", limit=1)
        hits2 = r2.get("hits", [])
        check("2. limit 下推：全局截断 1 条", len(hits2) == 1, f"n={len(hits2)}")

        # ── 场景 3：外部更新 fresh 自愈（核心）──
        # 独立 SDK 实例 C open A 盘面写 fact（模拟另一进程/机器更新）
        # A 的 bridge cache 已缓存 qa-a（此前查询）——mtime 检测须触发
        # invalidate→reload，fresh 结果含 C 的写入。
        c = LoomBox.open("qa-a", agent="agent:c", root=root)
        c.fact("repo", "c1", "alpha-c fresh")
        c.bridge.close()
        r3 = a.query_across([b], kind="fact")
        hits3 = r3.get("hits", [])
        texts = {h["text"] for h in hits3}
        check("3. 外部更新 fresh：A 的 query_across 含实例 C 的写入（mtime→invalidate→reload）",
              any("alpha-c fresh" in t for t in texts), f"n={len(hits3)} texts={sorted(texts)}")

        # ── 场景 4：行为等价（连续两次结果一致——cache 省略正确性）──
        r4a = a.query_across([b], kind="fact")
        r4b = a.query_across([b], kind="fact")
        ids_a = [h["id"] for h in r4a.get("hits", [])]
        ids_b = [h["id"] for h in r4b.get("hits", [])]
        check("4. 行为等价：连续两次 query_across 结果一致", ids_a == ids_b,
              f"{len(ids_a)} vs {len(ids_b)}")

        a.bridge.close()
        b.bridge.close()
    finally:
        shutil.rmtree(root, ignore_errors=True)

    print(f"\nquery_across 探针: {'ALL PASS' if passed else 'FAILED'}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
