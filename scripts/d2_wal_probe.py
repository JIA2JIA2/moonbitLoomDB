#!/usr/bin/env python3
"""D2 WAL 探针：写放大系数实测 + 撕裂恢复（明文/加密）+ 恢复窗口对照。

- 写放大系数 = (events.jsonl + box.snapshot) / events.jsonl（逻辑量本身），
  SDK 真实分批口径（50 ops/批 → 10k facts），SNAPSHOT_INTERVAL=5000 下
  验收 <2；
- 撕裂注入：events.jsonl 尾部追加半行（明文 JSON / 半截密文行）→ 重新
  open → 盒可打开且 stateHash == 完整前缀（D2 尾部截断容忍）；
- 恢复窗口对照：快照恢复 vs events 直载（节流 INTERVAL 加大的代价量化）。
"""
from __future__ import annotations
import json, sys, time
from pathlib import Path

REPO = str(Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/scripts")
sys.path.insert(0, REPO + "/platform/sdk/python")
from bench_delta import BridgeLong  # noqa: E402  (仅 ws 清理辅助)
from loomdb import Bridge, LoomBox  # noqa: E402

BASE = 10000
AGENT = "agent:t"
TASK = "d2-wal"
WS = str(Path(__file__).resolve().parent.parent / ".d2-probe-ws")


def clean_ws() -> None:
    ws = Path(WS)
    if ws.exists():
        for p in sorted(ws.rglob("*"), reverse=True):
            if p.is_file():
                p.unlink()
            else:
                p.rmdir()
        ws.rmdir()


def tear_tail(path: Path, half: str) -> None:
    with path.open("a", encoding="utf-8") as handle:
        handle.write("\n" + half)


def main() -> None:
    clean_ws()
    bl = Bridge()
    try:
        # ── 1. 写放大系数（明文盒，SDK 真实分批口径）──
        box = LoomBox.create(TASK, AGENT, root=WS, bridge=bl)
        t0 = time.perf_counter()
        for i in range(1, BASE + 1):
            box.fact("repo", f"k_{i}", f"val{i}")
        wall = (time.perf_counter() - t0) * 1000.0
        ep = box.store.events_path(TASK)
        sp = box.store.snapshot_path(TASK)
        events_bytes = ep.stat().st_size
        snap_bytes = sp.stat().st_size if sp.exists() else 0
        ratio = (events_bytes + snap_bytes) / events_bytes
        print(f"[write-amp] 10k facts SDK 落盘 {wall:.0f}ms")
        print(f"  events.jsonl={events_bytes // 1024}KB  "
              f"box.snapshot={snap_bytes // 1024}KB")
        print(f"  写放大系数 = {ratio:.2f}  （验收 <2）")
        snapshot_text = sp.read_text(encoding="utf-8")
        events_text = ep.read_text(encoding="utf-8")
        base_hash = box.state_hash()

        # ── 2. 恢复对照：SDK 真实恢复语义（_data() 组合快照+delta，P0-c
        # 断电一致性：快照落后时拼 delta）——两路径 stateHash 必须一致 ──
        combined = box._data()
        t0 = time.perf_counter()
        r = bl.call({"op": "events", "taskId": "d2-snap",
                     "agentId": AGENT, "data": combined,
                     "reload": True})
        assert r.get("ok"), r
        snap_ms = (time.perf_counter() - t0) * 1000.0
        snap_hash = bl.call({"op": "state_hash", "taskId": "d2-snap",
                             "agentId": AGENT})["stateHash"]
        rc = bl.call({"op": "apply", "taskId": "d2-snap", "agentId": AGENT,
                      "ops": [], "protocolVersion": 2, "omitStateHash": True})
        snap_count = rc.get("eventCount")
        t0 = time.perf_counter()
        r = bl.call({"op": "events", "taskId": "d2-events",
                     "agentId": AGENT, "data": events_text,
                     "reload": True})
        assert r.get("ok"), r
        events_ms = (time.perf_counter() - t0) * 1000.0
        events_hash = bl.call({"op": "state_hash", "taskId": "d2-events",
                               "agentId": AGENT})["stateHash"]
        re = bl.call({"op": "apply", "taskId": "d2-events", "agentId": AGENT,
                      "ops": [], "protocolVersion": 2, "omitStateHash": True})
        events_count = re.get("eventCount")
        print(f"  eventCount: 组合恢复={snap_count} vs 直载={events_count}")
        print(f"[recovery] 组合恢复（快照+delta） {snap_ms:.0f}ms vs "
              f"events 直载 {events_ms:.0f}ms（I=2000 口径——快照恢复相对直载的窗口收益）")
        print(f"  stateHash 一致: {snap_hash == events_hash == base_hash}")

        # ── 3. 明文撕裂注入：尾部半行 → 重新 open → 前缀恢复 ──
        tear_tail(ep, '{"id":"agent:t#10001","author":"agent:t","clock":100')
        box2 = LoomBox.open(TASK, AGENT, root=WS, bridge=bl)
        torn_hash = box2.state_hash()
        torn_count = len(
            [l for l in box2.store.events_path(TASK).read_text(
                encoding="utf-8").splitlines() if l.strip()])
        print(f"[torn-plain] 重新 open 可用: stateHash==前缀 "
              f"{torn_hash == base_hash}（盘面行数含半行={torn_count + 1}）")
        box2.fact("repo", "post-tear", "ok")  # 恢复后可继续写
        print(f"  撕裂恢复后追加写成功")

        # ── 4. 加密盒撕裂注入：半截密文行 → 重新 open → 前缀恢复 ──
        enc_task = TASK + "-enc"
        cbox = LoomBox.create(enc_task, AGENT, root=WS, bridge=bl,
                              encrypt=True, passphrase="probe-key")
        cbox.fact("repo", "alpha", "val1")
        cbox.fact("repo", "beta", "val2")
        enc_hash = cbox.state_hash()
        cep = cbox.store.events_path(enc_task)
        tear_tail(cep, "ENC1:broken:half")  # 半截密文行（GCM 校验必败）
        cbox2 = LoomBox.open(enc_task, AGENT, root=WS, bridge=bl,
                             passphrase="probe-key")
        enc_torn_hash = cbox2.state_hash()
        print(f"[torn-encrypted] 重新 open 可用: stateHash==前缀 "
              f"{enc_torn_hash == enc_hash}")
        cbox2.fact("repo", "post-tear", "ok")
        print(f"  加密撕裂恢复后追加写成功")
    finally:
        bl.close()
    clean_ws()


if __name__ == "__main__":
    main()
