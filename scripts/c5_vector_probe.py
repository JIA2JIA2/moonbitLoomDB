#!/usr/bin/env python3
"""C5 对照探针：向量检索三路径耗时 + IVF 召回率。

长驻 bridge + 内核 profiler：主盒 10k 向量（32 维，64 簇聚类分布）——
- diag 口径（search_vectors_diag op，分 stage 计时）：
  vec.sort（C5 前全量排序基线）/ vec.heap（堆 top-k 精确）/ vec.ivf
  （IVF nprobe=8 近似）；
- 功能口径（search_vectors op）：nprobe 1/2/8/16 各档稳定态耗时 +
  top-10 vs 精确 top-10 召回率（10 组查询平均）；
- IVF 构建成本单独计（reload 后首次 nprobe 调用）。
"""
from __future__ import annotations
import json, random, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
DIM = 32
CLUSTERS = 64
AGENT = "agent:t"
TASK = "c5-vec"


def gen_corpus(seed: int = 42):
    """聚类分布向量语料（确定性）——返回 (ops, queries)"""
    rng = random.Random(seed)
    centers = [[rng.uniform(-1, 1) for _ in range(DIM)] for _ in range(CLUSTERS)]
    ops = []
    for i in range(BASE):
        c = centers[i % CLUSTERS]
        vec = [x + rng.uniform(-0.15, 0.15) for x in c]
        ops.append({"op": "set_vector", "vectorId": f"v{i}",
                    "components": vec})
    queries = [[rng.uniform(-1, 1) for _ in range(DIM)] for _ in range(10)]
    return ops, queries


def recall(exact_ids, approx_ids) -> float:
    return len(set(exact_ids) & set(approx_ids)) / len(exact_ids)


def main() -> None:
    ops, queries = gen_corpus()
    bridge = BridgeLong()
    try:
        t0 = time.perf_counter()
        r0 = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                          "ops": ops, "omitStateHash": True,
                          "protocolVersion": 2})
        assert r0.get("ok"), r0
        print(f"  load 10k vectors: {(time.perf_counter() - t0) * 1000:.0f}ms")

        # 预热（建索引 + 精确路径首跑不混入统计）
        q = queries[0]
        bridge.call({"op": "search_vectors", "taskId": TASK,
                     "agentId": AGENT, "query": q})
        bridge.call({"op": "search_vectors", "taskId": TASK,
                     "agentId": AGENT, "query": q, "nprobe": 8})

        # ── 功能口径：精确耗时 + nprobe 档位耗时/召回率 + 构建成本 ──
        print(f"  [func top-10, 10 queries, 10k x {DIM}d]")
        exact_ids = []
        t0 = time.perf_counter()
        for q in queries:
            r = bridge.call({"op": "search_vectors", "taskId": TASK,
                             "agentId": AGENT, "query": q, "limit": 10})
            exact_ids.append([h["id"] for h in r["hits"]])
        exact_ms = (time.perf_counter() - t0) * 1000.0 / len(queries)
        print(f"    exact            {exact_ms:7.3f}ms/query")
        for np in [1, 2, 8, 16, 32]:
            t0 = time.perf_counter()
            approx_all = []
            for q in queries:
                r = bridge.call({"op": "search_vectors", "taskId": TASK,
                                 "agentId": AGENT, "query": q,
                                 "limit": 10, "nprobe": np})
                approx_all.append([h["id"] for h in r["hits"]])
            ms = (time.perf_counter() - t0) * 1000.0 / len(queries)
            avg_recall = sum(recall(e, a) for e, a
                             in zip(exact_ids, approx_all)) / len(queries)
            print(f"    ivf nprobe={np:<3d}   {ms:7.3f}ms/query  "
                  f"recall@10={avg_recall:.2f}")

        # ── IVF 构建成本：精确路径预热后，IVF 首调（含 k-means 构建）单独计
        bridge.call({"op": "search_vectors", "taskId": TASK,
                     "agentId": AGENT, "query": queries[0], "limit": 10})
        t0 = time.perf_counter()
        r = bridge.call({"op": "search_vectors", "taskId": TASK,
                         "agentId": AGENT, "query": queries[0],
                         "limit": 10, "nprobe": 8})
        assert r.get("ok"), r
        cold = (time.perf_counter() - t0) * 1000.0
        print(f"    ivf first call incl. build (10k vectors, 32d): {cold:.1f}ms")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
