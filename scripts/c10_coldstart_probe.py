#!/usr/bin/env python3
"""C10 基线探针：10k 盒冷启动分段计时（真重启 bridge）。

模拟 SDK 冷启动链路（P0-e 已有）：进程 1 灌 10k facts → dump_search_index +
box.snapshot 导出 → 杀进程 → 进程 2 apply 传 LOOMDB1 快照（P2-13 反序列化
跳过 JSONL/rebuild）→ load_search_index 注入 → 各首查惰性构建分段计时。
对照 PLAN C10 验收「10k 事件冷启动 < 100ms」。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "c10-cold"


def mk_ops() -> list:
    return [{"op": "put_fact", "subject": "repo", "predicate": f"k_{i}",
             "object": f"val{i}"} for i in range(1, BASE + 1)]


def ms(t0: float) -> float:
    return (time.perf_counter() - t0) * 1000.0


def main() -> None:
    # ── 进程 1：灌盒 + 导出快照/索引 ──
    bridge = BridgeLong()
    try:
        t = time.perf_counter()
        r = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                         "ops": mk_ops(), "omitStateHash": True,
                         "protocolVersion": 4, "lastSnapshotClock": 0})
        assert r.get("ok"), r
        print(f"[p1] apply 10k: {ms(t):.0f}ms")
        t = time.perf_counter()
        r = bridge.call({"op": "dump_search_index", "taskId": TASK,
                         "agentId": AGENT})
        assert r.get("ok"), r
        index_payload = {"clock": r["clock"], "count": r["count"],
                         "hits": r["hits"]}
        print(f"[p1] dump_search_index: {ms(t):.0f}ms "
              f"(hits={index_payload['count']})")
        t = time.perf_counter()
        r = bridge.call({"op": "snapshot", "taskId": TASK, "agentId": AGENT})
        assert r.get("ok"), r
        snapshot_text = r["snapshot"]
        print(f"[p1] snapshot export: {ms(t):.0f}ms "
              f"({len(snapshot_text) // 1024}KB)")
    finally:
        bridge.close()

    # ── 进程 2：真冷启动（新 bridge 进程，缓存全空）──
    bridge = BridgeLong()
    try:
        # SDK 冷启动等价（C10 后口径）：events op 传快照文本（bridge store
        # 解析 LOOMDB1 行 → import_box 反序列化直建状态 + warm_derived_indexes
        # 顺带内存构建全部读路径索引）。P0-e 的 load_search_index JSON 通道
        # 已移除（实测负优化 453ms > 惰性重建 110ms——SDK 不再调用）。
        bridge.call({"op": "profile", "enable": True, "reset": True})
        t = time.perf_counter()
        r = bridge.call({"op": "events", "taskId": TASK, "agentId": AGENT,
                         "data": snapshot_text, "reload": True})
        assert r.get("ok"), r
        print(f"[p2] events(snapshot) 冷启动反序列化: {ms(t):.0f}ms")
        rep = json.loads(bridge.call({"op": "profile"})["profile"])
        stages = {k.strip(): v for k, v in rep.items()}
        warm = stages.get("index.warm", {"calls": 0, "elapsedMs": 0})
        print(f"    其中 index.warm（C10 预热）: {warm['elapsedMs']:.0f}ms "
              f"({warm['calls']} calls)")
        # 首查分段：search（C10 后倒排缓存命中——基线为惰性重建 36ms）
        t = time.perf_counter()
        r = bridge.call({"op": "search", "taskId": TASK, "agentId": AGENT,
                         "text": "val9"})
        assert r.get("ok"), r
        print(f"[p2] 首查 search: {ms(t):.0f}ms (hits={len(r.get('hits', []))})")
        t = time.perf_counter()
        r = bridge.call({"op": "search", "taskId": TASK, "agentId": AGENT,
                         "text": "val9"})
        assert r.get("ok"), r
        print(f"[p2] 二查 search: {ms(t):.0f}ms")
        # context/timeline：首查 vs 二查对照（区分索引因素与恒定视图计算）
        t = time.perf_counter()
        r = bridge.call({"op": "context", "taskId": TASK, "agentId": AGENT})
        assert r.get("ok"), r
        c1 = ms(t)
        t = time.perf_counter()
        r = bridge.call({"op": "context", "taskId": TASK, "agentId": AGENT})
        assert r.get("ok"), r
        print(f"[p2] context 首查: {c1:.0f}ms / 二查: {ms(t):.0f}ms")
        t = time.perf_counter()
        r = bridge.call({"op": "timeline", "taskId": TASK, "agentId": AGENT})
        assert r.get("ok"), r
        t1 = ms(t)
        t = time.perf_counter()
        r = bridge.call({"op": "timeline", "taskId": TASK, "agentId": AGENT})
        assert r.get("ok"), r
        print(f"[p2] timeline 首查: {t1:.0f}ms / 二查: {ms(t):.0f}ms")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
