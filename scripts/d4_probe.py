#!/usr/bin/env python3
"""D4 基线探针：单盒 100k 事件全链实测（读写与校验，PLAN D4 验收）。

分段计时与成败：
1. create + apply 100k facts（SDK 分片 50 ops/批 × 2000 批；首批 data=
   全量 events.jsonl ~15MB——bridge stdio 读行上限的实测点，P1/P2 记录
   的阈值收紧风险）；
2. 盘面体积与 snapshot 导出 + state_hash；
3. verify_integrity 校验；
4. 真重启 bridge 冷恢复（data 全量重传——15MB 单行实测点 2）；
5. 首查 search + stream_search + stateHash 与原盒一致。
失败模式即 D4 分片的真实缺口定位。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
sys.path.insert(0, REPO + "/platform/sdk/python")
from loomdb import Bridge, LoomBox  # noqa: E402

BASE = 100000
AGENT = "agent:t"
WS = str(Path(__file__).resolve().parent.parent / ".d4-probe-ws")
TASK = "d4-100k"


def clean_ws() -> None:
    ws = Path(WS)
    if ws.exists():
        for p in sorted(ws.rglob("*"), reverse=True):
            if p.is_file():
                p.unlink()
            else:
                p.rmdir()
        ws.rmdir()


def main() -> None:
    clean_ws()
    bridge = Bridge()
    try:
        # ── 1. create + apply 100k（SDK 分片；首批 data 全量传输实测）──
        box = LoomBox.create(TASK, AGENT, root=WS, bridge=bridge)
        ops = [{"op": "put_fact", "subject": "repo",
                "predicate": f"k_{i}", "object": f"val{i}"}
               for i in range(1, BASE + 1)]
        t0 = time.perf_counter()
        box._apply(ops)
        apply_ms = (time.perf_counter() - t0) * 1000.0
        print(f"[1] apply 100k（2000 批）: {apply_ms:.0f}ms "
              f"(≈{apply_ms / BASE * 1000:.0f}µs/op)")
        ep = box.store.events_path(TASK)
        print(f"    events.jsonl = {ep.stat().st_size // 1024 // 1024}MB")

        # ── 2. state_hash + checkpoint 全链（SDK snapshot=checkpoint）+ 快照导出对照 ──
        t0 = time.perf_counter()
        h1 = box.state_hash()
        hash_ms = (time.perf_counter() - t0) * 1000.0
        t0 = time.perf_counter()
        cp = box.snapshot()  # checkpoint 全链（bridge snapshot op + 落盘）
        cp_ms = (time.perf_counter() - t0) * 1000.0
        t0 = time.perf_counter()
        sa = bridge.call({"op": "snapshot_at", "taskId": TASK, "agentId": AGENT,
                      "at": f"E{BASE}"})
        assert sa.get("ok"), sa
        sa_ms = (time.perf_counter() - t0) * 1000.0
        print(f"[2] state_hash: {hash_ms:.0f}ms  checkpoint 全链: "
              f"{cp_ms:.0f}ms  export_text（snapshot_at E{BASE}）: {sa_ms:.0f}ms "
              f"({int(sa['contentLen']) // 1024 // 1024}MB)")

        # ── 3. seal → verify_integrity 校验全链（bridge 直通 op）──
        r = bridge.call({"op": "seal_integrity", "taskId": TASK,
                         "agentId": AGENT})
        assert r.get("ok"), r
        t0 = time.perf_counter()
        rep = bridge.call({"op": "verify_integrity", "taskId": TASK,
                           "agentId": AGENT})
        assert rep.get("ok"), rep
        verify_ms = (time.perf_counter() - t0) * 1000.0
        print(f"[3] seal→verify_integrity: {verify_ms:.0f}ms  "
              f"ok={rep['ok']}  checked={rep['checked']}")

        # ── 4. 真重启冷恢复（盘面 events.jsonl 直读——29MB 单行实测点 2）──
        data = box.store.events_path(TASK).read_text(encoding="utf-8")
        print(f"    冷恢复 data 载荷 = {len(data) // 1024 // 1024}MB")
        del box
        bridge.close()
        bridge2 = Bridge()
        try:
            t0 = time.perf_counter()
            r = bridge2.call({"op": "events", "taskId": TASK,
                              "agentId": AGENT, "data": data,
                              "reload": True})
            assert r.get("ok"), r
            reopen_ms = (time.perf_counter() - t0) * 1000.0
            print(f"[4] 冷恢复（events data 15MB 单行）: {reopen_ms:.0f}ms")
            t0 = time.perf_counter()
            h2 = bridge2.call({"op": "state_hash", "taskId": TASK,
                               "agentId": AGENT})["stateHash"]
            q_ms = (time.perf_counter() - t0) * 1000.0
            print(f"[5] 首查 state_hash: {q_ms:.0f}ms  "
                  f"hash 一致: {h2 == h1}")
            t0 = time.perf_counter()
            r = bridge2.call({"op": "search", "taskId": TASK,
                              "agentId": AGENT, "text": "val99999"})
            search_ms = (time.perf_counter() - t0) * 1000.0
            print(f"    首查 search: {search_ms:.0f}ms "
                  f"(hits={len(r.get('hits', []))})")
        finally:
            bridge2.close()
    finally:
        clean_ws()


if __name__ == "__main__":
    main()
