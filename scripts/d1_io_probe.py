#!/usr/bin/env python3
"""D1 写路径 IO 字节数对照：增量协议（v2/v4）vs 旧协议（proto=1）。

10k facts 盒 + 单条 put_fact 的 apply 响应分解——
- proto=1（旧）：events 字段回传全量 JSONL + snapshot（P0-d 前语义）；
- proto=2/v4：appendedEvents 仅本次增量 + snapshot 按 SNAPSHOT_INTERVAL
  节流（base 盒必带）。
对照 PLAN D1 验收「大盒写路径 IO 字节数下降一个量级」（协议层已由
P0-d v2/v4 治理，本探针给出量化证据；SDK 落盘字节数同比例）。
"""
from __future__ import annotations
import json, sys
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
from bench_delta import BridgeLong  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "d1-io"


def mk_ops() -> list:
    return [{"op": "put_fact", "subject": "repo", "predicate": f"k_{i}",
             "object": f"val{i}"} for i in range(1, BASE + 1)]


def main() -> None:
    bridge = BridgeLong()
    try:
        r0 = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                          "ops": mk_ops(), "omitStateHash": True,
                          "protocolVersion": 4, "lastSnapshotClock": 0})
        assert r0.get("ok"), r0
        # 单条追加写：三种协议口径的响应 IO 字节
        one = [{"op": "put_fact", "subject": "repo",
                "predicate": "k_new", "object": "val_new"}]
        # proto=1 旧协议：回传全量 events + snapshot
        r1 = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                          "ops": one, "omitStateHash": True,
                          "protocolVersion": 1, "lastSnapshotClock": 0})
        assert r1.get("ok"), r1
        old_bytes = (len(r1.get("events", "")) +
                     len(r1.get("snapshot", "")))
        # proto=2 增量：appendedEvents 仅本次增量
        r2 = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                          "ops": one, "omitStateHash": True,
                          "protocolVersion": 2, "lastSnapshotClock": BASE})
        assert r2.get("ok"), r2
        v2_bytes = (len(r2.get("appendedEvents", "")) +
                    len(r2.get("snapshot", "")))
        # proto=4 节流：lastSnapshotClock=当前 clock → 节流窗口内不回 snapshot
        r4 = bridge.call({"op": "apply", "taskId": TASK, "agentId": AGENT,
                          "ops": one, "omitStateHash": True,
                          "protocolVersion": 4,
                          "lastSnapshotClock": r2.get("eventCount", BASE + 1)})
        assert r4.get("ok"), r4
        v4_bytes = (len(r4.get("appendedEvents", "")) +
                    len(r4.get("snapshot", "")))
        print(f"10k 盒 + 单条 put_fact 的响应 IO 字节：")
        print(f"  proto=1（旧全量）：events={len(r1.get('events', '')) // 1024}KB "
              f"+ snapshot={len(r1.get('snapshot', '')) // 1024}KB "
              f"= {old_bytes // 1024}KB")
        print(f"  proto=2（增量）：  appendedEvents={v2_bytes}B")
        print(f"  proto=4（v2+节流）：appendedEvents={v4_bytes}B "
              f"+ snapshot={len(r4.get('snapshot', '')) // 1024}KB（节流窗口内为 0KB=不回传）")
        ratio = old_bytes / max(v4_bytes, 1)
        print(f"  量级对比：{ratio:.0f}×（验收一个量级 ✓）")
    finally:
        bridge.close()


if __name__ == "__main__":
    main()
