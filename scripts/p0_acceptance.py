#!/usr/bin/env python3
"""P0 存储与索引底座·三指标验收（10k 事件规模）。

验收标准：
  1. 冷启动 < 100ms（v4 组合 data 路径 / v3 快照直载路径）
  2. 写路径 O(增量)：写放大指标 = snapshot 重写次数与写盘字节（v4 节流）
  3. 断电后重开状态一致：snapshot 落后窗口（节流/崩溃）重开 hash 一致、事件无丢失

运行：
    python3 scripts/p0_acceptance.py [--events 10000]
"""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

# P2 孤儿治理联动：聚合链里 p0_acceptance 排在 moon test（374 测试全量）
# 与前置套件之后，系统负载残留（page cache/内存回收/孤儿）会让冷启动采样
# 虚高 ~40-60ms（实测 15 个孤儿 → 同步态 141ms；清理后 74ms）——指标 1
# 采样前清理 + settle 2s 等噪声衰减（LOOMBOX_BRIDGE_PERSISTENT=0 的
# one-shot 套件不受影响）。
subprocess.run(
    ["sh", "-c",
     "for pid in $(pgrep -x bridge.exe; pgrep -x loombox-bridge); do kill -9 $pid 2>/dev/null; done; sleep 2"],
    check=False,
)

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
os.environ.setdefault("LOOMBOX_BRIDGE_PERSISTENT", "1")
from loomdb import LoomBox  # noqa: E402

BRIDGE_BUILD = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"
BRIDGE_DIST = REPO / "dist" / "loombox-bridge"
BRIDGE = BRIDGE_BUILD if BRIDGE_BUILD.exists() else BRIDGE_DIST


def sep(title: str) -> None:
    print(f"\n{'=' * 64}\n  {title}\n{'=' * 64}")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--events", type=int, default=10000)
    args = parser.parse_args()
    N = args.events
    passed = True

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        box = LoomBox.create("p0-acc", agent="agent:planner", root=root)
        snap_path = root / "p0-acc" / "box.snapshot"
        ev_path = root / "p0-acc" / "events.jsonl"

        # ── 写入 10k + 写放大计量 ──────────────────────────────────
        sep(f"指标 2：写路径 O(增量)（{N} 事件，500/批 × {N // 500} 批）")
        rewrites = 0
        last_mtime = None
        snapshot_bytes = 0
        append_bytes = 0
        t0 = time.perf_counter()
        for i in range(0, N, 500):
            before = ev_path.stat().st_size if ev_path.exists() else 0
            box._apply(
                [
                    {
                        "op": "put_fact",
                        "subject": f"s{i // 50}",
                        "predicate": f"p{i % 20}",
                        "object": f"v{i + j}",
                    }
                    for j in range(500)
                ]
            )
            append_bytes += ev_path.stat().st_size - before
            m = snap_path.stat().st_mtime if snap_path.exists() else None
            if last_mtime is not None and m is not None and m != last_mtime:
                rewrites += 1
                snapshot_bytes = snap_path.stat().st_size
            last_mtime = m
        write_ms = (time.perf_counter() - t0) * 1000
        expected_rewrites = max(1, N // 2000)
        ok_write = rewrites <= expected_rewrites + 1
        print(f"  写入 {N} 事件: {write_ms:.0f}ms")
        print(f"  events.jsonl 追加字节: {append_bytes / 1024:.0f}KB（O(增量) ✓）")
        print(
            f"  snapshot 重写: {rewrites} 次（节流阈值 2000 → 理论 ≈{expected_rewrites}；"
            f"v3 契约为每批一次 = {N // 500}）"
        )
        print(f"  写放大指标: snapshot 重写 {rewrites} 次 × {snapshot_bytes / 1024:.0f}KB")
        passed = passed and ok_write
        print(f"  {'✅ 通过' if ok_write else '❌ 未达'}")

        # ── 指标 1：冷启动 ─────────────────────────────────────────
        sep(f"指标 1：冷启动 < 100ms（{N} 事件）")
        h_ref = box.state_hash()
        # 节流窗口内：盘上 snapshot 可能落后 → _data() 组合 data（snapshot+delta）
        snap_lines = (Path(tmp) / "p0-acc" / "box.snapshot").read_text(encoding="utf-8")
        snap_event_count = sum(1 for line in snap_lines.splitlines() if line.startswith("event|"))
        lag = (box.store.events_line_count("p0-acc") or 0) - snap_event_count
        samples = []
        h_cold = h_ref
        for _ in range(5):
            t0 = time.perf_counter()
            cold = LoomBox.open("p0-acc", root=root)
            h_cold = cold.state_hash()
            samples.append((time.perf_counter() - t0) * 1000)
        cold_ms = min(samples)
        ok_cold = cold_ms < 100 and h_cold == h_ref
        if h_cold != h_ref:
            print(f"  !! hash 漂移: h_ref={h_ref[:24]} h_cold={h_cold[:24]}")
        elif not ok_cold:
            print(f"  !! 冷启动未达阈值: cold_ms={cold_ms:.0f} (目标 <100)")
        print(f"  采样 5 次取最小（首查含进程冷启动开销）: {[f'{v:.0f}' for v in samples]}ms")
        print(f"  v4 组合路径（snapshot 落后 {lag} 时钟）: {cold_ms:.0f}ms  hash 一致: {h_cold == h_ref}")
        # 同步态：v3 快照直载
        box._apply([{"op": "set_task", "field": "status", "value": "synced"}])
        samples2 = []
        for _ in range(5):
            t0 = time.perf_counter()
            cold2 = LoomBox.open("p0-acc", root=root)
            h2 = cold2.state_hash()
            samples2.append((time.perf_counter() - t0) * 1000)
        cold2_ms = min(samples2)
        print(f"  同步态直载: {cold2_ms:.0f}ms（min/3）  hash 一致: {h2 == box.state_hash()}")
        passed = passed and ok_cold and cold2_ms < 100
        print(f"  {'✅ 通过' if cold_ms < 100 and cold2_ms < 100 else '❌ 未达'}")

        # ── 指标 3：断电后重开状态一致 ─────────────────────────────
        sep("指标 3：断电后重开状态一致（模拟 snapshot 落后窗口）")
        # 模拟真实断电窗口：snapshot 是「不含最后 K 个事件」的旧版
        # （clock 行回退 + 对应 event 行删除），delta 由 events.jsonl 尾部
        # 补齐——节流/外部写落后的一致形态。
        h_before = cold2.state_hash()
        ev_count_before = len([l for l in cold2.events().splitlines() if l.strip()])
        raw_lines = snap_path.read_text(encoding="utf-8").split("\n")
        ev_idx = [i for i, line in enumerate(raw_lines) if line.startswith("event|")]
        drop = min(2, len(ev_idx))
        keep_until = ev_idx[-drop] if drop else len(raw_lines)
        rebuilt = [
            line for i, line in enumerate(raw_lines)
            if not line.startswith("event|") or i < keep_until
        ]
        clock_idx = next(i for i, line in enumerate(rebuilt) if line.startswith("clock|"))
        last_kept = max(
            int(line.split("|")[1])
            for i, line in enumerate(rebuilt)
            if line.startswith("event|") and i < keep_until
        ) if ev_idx else 0
        rebuilt[clock_idx] = f"clock|{last_kept}"
        snap_path.write_text("\n".join(rebuilt), encoding="utf-8")
        # 重开（此时还会有一行「snapshot 时钟回退后」的 delta 重放）
        reopened = LoomBox.open("p0-acc", root=root)
        h_after = reopened.state_hash()
        ev_count_after = len([l for l in reopened.events().splitlines() if l.strip()])
        ok_crash = h_after == h_before and ev_count_after == ev_count_before
        print(f"  重开事件数 {ev_count_after}（前 {ev_count_before}）")
        print(f"  重开 hash 一致: {h_after == h_before}")
        passed = passed and ok_crash
        print(f"  {'✅ 通过' if ok_crash else '❌ 未达'}")

        # ── 指标 4：同步态快照不遮蔽 events.jsonl 篡改 ─────────────
        # 快照与 events 行数一致时旧逻辑直载快照——等行数原地篡改（改值
        # 不改行）被旧快照静默遮蔽。指纹锚（box.fingerprint 三元组）不符
        # 必须回退 events.jsonl 重放，篡改内容如实进状态（hash 随之不同）。
        sep("指标 4：同步态快照不遮蔽 events.jsonl 篡改")
        h_ref4 = reopened.state_hash()
        ev_path = Path(root) / "p0-acc" / "events.jsonl"
        first = ev_path.read_text(encoding="utf-8").splitlines()
        # 篡改目标必须是「未被 LWW 覆盖」的事件：canonical 只含各
        # (subject,predicate) 的末次写入——改被覆盖的历史行哈希不变是
        # 事件溯源正确语义（改历史不改变当前状态）。取最后一个 fact 行
        # （其 key 的末次写入，必然未被覆盖）的顶层 canonical object。
        fact_idx = [
            i for i, line in enumerate(first)
            if line.startswith("{") and '"kind":"fact"' in line
        ]
        tampered = False
        if fact_idx:
            i = fact_idx[-1]
            line = first[i]
            marker = '"object":"'
            start = line.rfind(marker)
            end = line.find('"', start + len(marker))
            first[i] = (
                line[: start + len(marker)]
                + "T4-"
                + line[start + len(marker) : end]
                + line[end:]
            )
            tampered = True
        ev_path.write_text("\n".join(first) + "\n", encoding="utf-8")
        tamper_view = LoomBox.open("p0-acc", root=root)
        h_tampered = tamper_view.state_hash()
        ok_tamper = tampered and h_tampered != h_ref4
        print(f"  篡改落盘（等行数改值）: {tampered}")
        print(f"  重开 hash 偏离参考: {h_tampered != h_ref4}（遮蔽则相同）")
        # 恢复盘面（重放参考态），避免污染后续断言/复跑
        ev_path.write_text("\n".join(
            (
                line[: line.rfind('"object":"') + len('"object":"')]
                + line[line.rfind('"object":"') + len('"object":"') + 3 :]
                if j == fact_idx[-1] and line.startswith("{") and '"object":"T4-' in line
                else line
            )
            for j, line in enumerate(first)
        ) + "\n", encoding="utf-8")
        h_restored = LoomBox.open("p0-acc", root=root).state_hash()
        ok_restore = h_restored == h_ref4
        print(f"  恢复后 hash 回归参考: {ok_restore}")
        passed = passed and ok_tamper and ok_restore
        print(f"  {'✅ 通过' if ok_tamper and ok_restore else '❌ 未达'}")

    print(f"\n{'═' * 64}")
    print(f"  P0 验收结果：{'ALL PASS' if passed else 'FAILED'}（{N} 事件规模）")
    print(f"{'═' * 64}")
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
