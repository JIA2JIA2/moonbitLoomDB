#!/usr/bin/env python3
"""C9 对照探针：stream_search 分页遍历总开销。

长驻 bridge：主盒 10k facts（predicate=k_i / object=v_i），稀疏查询
"v_9"（object 含 v_9 的命中 ~1111 条）——
- 旧路径代理：命中数 M 次 search op（每页全量候选验证 + 命中集构建 + 排序；
  线性找占比小，代理对旧成本略保守）；
- 新路径：M 次 stream_search op（倒排单种子 + 验证早停，每页只验证
  cursor 后候选——验证成本域 O(总候选)）。
对比分页遍历总开销（PLAN 验收 O(N·页数) → O(N)）；另测深 cursor 单页。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "c9-stream"
# 查询词须 ≥3 字符且归一化后不被剥除（search_normalize 剥除标点/空白，
# 下划线被剥——"v_9" 归一化后 "v9" 仅 2 字符会走 fallback 路径，测不到
# C9 倒排路径）——object 用 "val{i}"、query "val9"（4 字符）
QUERY = "val9"


def mk_events(start: int, count: int, agent: str = AGENT) -> str:
    lines = []
    for i in range(start, start + count):
        lines.append(json.dumps({
            "id": f"{agent}#{i}", "author": agent, "clock": i,
            "kind": "fact", "subject": "repo",
            "predicate": f"k_{i}", "object": f"val{i}", "source": agent,
        }))
    return "\n".join(lines)


def main() -> None:
    bridge = BridgeLong()
    try:
        r0 = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                          "data": mk_events(1, BASE), "reload": True})
        assert r0.get("ok"), r0
        # 预热（索引构建）
        bridge.call({"op": "search", "taskId": TASK, "agentId": AGENT,
                     "text": QUERY})
        bridge.call({"op": "stream_search", "taskId": TASK,
                     "agentId": AGENT, "text": QUERY})

        # 命中数（search 全量）
        r = bridge.call({"op": "search", "taskId": TASK, "agentId": AGENT,
                         "text": QUERY})
        assert r.get("ok"), r
        hits = r.get("hits", [])
        m = len(hits)
        print(f"  query={QUERY!r} hits={m} (of {BASE} facts)")

        # ── 旧路径代理：M 次 search op（每页全量候选验证+构建+排序）──
        N = 5
        t0 = time.perf_counter()
        for _ in range(N):
            for _page in range(m):
                r = bridge.call({"op": "search", "taskId": TASK,
                                 "agentId": AGENT, "text": QUERY})
                assert r.get("ok"), r
        old_total = (time.perf_counter() - t0) * 1000.0 / N
        print(f"  [old proxy]  {m} pages via search op: "
              f"total={old_total:9.1f}ms  per-page={old_total / m:7.3f}ms")

        # ── 新路径：M 次 stream_search op（单步游标遍历）──
        t0 = time.perf_counter()
        for _ in range(N):
            cursor = None
            pages = 0
            while True:
                payload = {"op": "stream_search", "taskId": TASK,
                           "agentId": AGENT, "text": QUERY}
                if cursor is not None:
                    payload["cursor"] = cursor
                r = bridge.call(payload)
                assert r.get("ok"), r
                hit = r["hit"]
                if hit is None:
                    break
                cursor = hit["eventId"]
                pages += 1
            assert pages == m, f"pages {pages} != {m}"
        new_total = (time.perf_counter() - t0) * 1000.0 / N
        print(f"  [new stream] {m} pages via stream_search op: "
              f"total={new_total:9.1f}ms  per-page={new_total / m:7.3f}ms")
        print(f"  traversal speedup: {old_total / new_total:.1f}x")

        # ── 深 cursor 单页口径：cursor=E{9000}（跳过 ~9000 候选）──
        cursor = f"{AGENT}#{9000}"
        t0 = time.perf_counter()
        for _ in range(20):
            r = bridge.call({"op": "search", "taskId": TASK,
                             "agentId": AGENT, "text": QUERY})
            assert r.get("ok"), r
        search_deep = (time.perf_counter() - t0) * 1000.0 / 20
        t0 = time.perf_counter()
        for _ in range(20):
            r = bridge.call({"op": "stream_search", "taskId": TASK,
                             "agentId": AGENT, "text": QUERY,
                             "cursor": cursor})
            assert r.get("ok"), r
        stream_deep = (time.perf_counter() - t0) * 1000.0 / 20
        print(f"  [deep cursor E9000] search(旧每页代理)={search_deep:.3f}ms  "
              f"stream_search(新)={stream_deep:.3f}ms")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
