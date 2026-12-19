#!/usr/bin/env python3
"""D3 验收探针：冷数据占比 >80% 时热查询不受影响（PLAN D3）。

场景：10k facts 盒 compact(at=E8000)——8k 冷事件归档（box.archive.jsonl，
事件本体保留）+ 2k 热段——追加 500 热事件后对照：
- 热查询正确性：search 命中数与基线一致（归约态保留全部实体）；
- 热查询耗时：分层 ≤ 基线×1.1（不受影响）；
- 分层盘面：events.jsonl 热段行数 / archive 归档行数 / snapshot 存在；
- 恢复链：重开（events op data=_data 组合）stateHash == 分层前（compact
  契约 hash 不变）+ 逻辑 eventCount；
- 语义边界如实记录：timeline/at_event 为事件级视图——prefix 事件本体
  在归档（read_archive 按需冷查询），热段事件视图不受影响。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
sys.path.insert(0, REPO + "/platform/sdk/python")
from loomdb import Bridge, LoomBox  # noqa: E402

BASE = 10000
HOT = 8000  # compact 切点（80% 冷）
AGENT = "agent:t"
WS = str(Path(__file__).resolve().parent.parent / ".d3-probe-ws")


def clean_ws() -> None:
    ws = Path(WS)
    if ws.exists():
        for p in sorted(ws.rglob("*"), reverse=True):
            if p.is_file():
                p.unlink()
            else:
                p.rmdir()
        ws.rmdir()


def timed(fn) -> tuple[any, float]:
    t0 = time.perf_counter()
    result = fn()
    return result, (time.perf_counter() - t0) * 1000.0


def hot_queries(bl: Bridge, task: str, label: str) -> dict:
    """热查询四件套计时 + search 命中数（正确性口径）。"""
    out: dict[str, any] = {}
    hits, ms = timed(lambda: bl.call({"op": "search", "taskId": task,
                                      "agentId": AGENT, "text": "val5"}))
    assert hits.get("ok"), hits
    out["search_hits"] = len(hits["hits"])
    out["search_ms"] = ms
    ctx, ms = timed(lambda: bl.call({"op": "context", "taskId": task,
                                     "agentId": AGENT}))
    assert ctx.get("ok"), ctx
    out["context_ms"] = ms
    tl, ms = timed(lambda: bl.call({"op": "timeline", "taskId": task,
                                    "agentId": AGENT}))
    assert tl.get("ok"), tl
    out["timeline_len"] = len(tl["timeline"])
    out["timeline_ms"] = ms
    print(f"  [{label}] search={out['search_ms']:.1f}ms"
          f"({out['search_hits']} hits)  context={out['context_ms']:.1f}ms  "
          f"timeline={out['timeline_ms']:.1f}ms({out['timeline_len']} 事件)")
    return out


def main() -> None:
    clean_ws()
    bl = Bridge()
    try:
        # ── 1. 基线盒：10k facts 未分层热查询 ──
        base = LoomBox.create("d3-base", AGENT, root=WS, bridge=bl)
        for i in range(1, BASE + 1):
            base.fact("repo", f"k_{i}", f"val{i}")
        base_hash = base.state_hash()
        print(f"[baseline] 10k facts stateHash={base_hash[:20]}…")
        base_q = hot_queries(bl, "d3-base", "baseline 全量")

        # ── 2. 分层盒：同数据 → compact(E8000) → 80% 冷归档 ──
        tier = LoomBox.create("d3-tier", AGENT, root=WS, bridge=bl)
        for i in range(1, BASE + 1):
            tier.fact("repo", f"k_{i}", f"val{i}")
        # 注意：stateHash 含 task 归属（B7 契约）——跨 task hash 对比无意义；
        # 同数据对照口径用 search 命中数（task 无关），恢复链用同 task hash
        pre_hash = tier.state_hash()
        rep = tier.compact(at=f"E{HOT}")
        print(f"[compact] removed={rep['removed']} kept={rep['kept']} "
              f"archived={rep['archived']}  stateHash 不变(compact 契约): "
              f"{tier.state_hash() == pre_hash}")
        # 冷占比 80%
        cold_ratio = rep["archived"] / (rep["archived"] + rep["kept"])
        print(f"  冷数据占比 = {cold_ratio:.0%}（验收 >80% 场景）")
        # 500 热事件追加（分层后增量写）
        for i in range(BASE, BASE + 500):
            tier.fact("repo", f"hot_{i}", f"val{i}")
        tier_hash = tier.state_hash()

        # ── 3. 分层盘面验证 ──
        ep = tier.store.events_path(TASK := "d3-tier")
        ap = tier.store.archive_path(TASK)
        hot_lines = len([l for l in ep.read_text(encoding="utf-8").splitlines()
                         if l.strip()])
        arch_lines = len([l for l in tier.store.read_archive(TASK)
                          .splitlines() if l.strip()])
        print(f"[tiering] events.jsonl={hot_lines} 行（热段）  "
              f"archive={arch_lines} 行（冷归档）  snapshot 存在: "
              f"{tier.store.snapshot_path(TASK).exists()}")
        assert hot_lines == BASE - HOT + 500
        assert arch_lines == HOT

        # ── 4. 恢复链：同 task 组合恢复 → stateHash 一致 ──
        data = tier._data()
        bl.call({"op": "events", "taskId": "d3-tier", "agentId": AGENT,
                 "data": data, "reload": True})
        restore_hash = bl.call({"op": "state_hash", "taskId": "d3-tier",
                                "agentId": AGENT})["stateHash"]
        rc = bl.call({"op": "apply", "taskId": "d3-tier", "agentId": AGENT,
                      "ops": [], "protocolVersion": 2, "omitStateHash": True})
        print(f"[restore] stateHash==分层前: {restore_hash == tier_hash}  "
              f"逻辑 eventCount={rc.get('eventCount')}（预期 {BASE + 500}）")

        # ── 5. 分层后热查询对照（不受影响验收）──
        tier_q = hot_queries(bl, "d3-tier", "tiered 冷80%+500热")
        ok_hits = tier_q["search_hits"] == base_q["search_hits"]
        ok_time = (tier_q["search_ms"] <= base_q["search_ms"] * 1.1 + 5 and
                   tier_q["context_ms"] <= base_q["context_ms"] * 1.1 + 5)
        print(f"[verdict] search 命中数一致: {ok_hits}  "
              f"热查询耗时不受影响: {ok_time}")
    finally:
        bl.close()
    clean_ws()


if __name__ == "__main__":
    main()
