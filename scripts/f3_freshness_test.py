#!/usr/bin/env python3
"""F3 外部写入感知测试：指纹三元组（ino+size+mtime_ns）替换纯 mtime。

设计
----
真实 bridge 端到端（wasm MVP 产物 + moonrun wrapper，D5 同款验证路径）。
产物/运行时缺失时 skip，不阻塞其他环境的套件运行。

plan.md F3 验收：外部进程改写后 100% 感知（inode + size + mtime 组合）。
纯 mtime 检测的同秒盲区用 os.utime 把 mtime_ns 重置为写前值确定性模拟
（不依赖本机 FS 粒度），旧方案在这些构造下必漏检、新方案必感知。

覆盖
----
1. 同秒追加漏检：mtime 重置 + size 变 → events() 感知外部事件
2. tmp+rename 替换：size/mtime 均不变、仅 ino 变（等长改写内容）→ 感知
   （旧方案 size+mtime 双同 → 必漏检；ino 分量的独立价值）
3. 原地等长覆盖：size/ino 不变、mtime_ns 变 → 感知（ext4 纳秒粒度；
   粒度受限 FS 上该场景属组合方案理论残余，真实外部写由 1/2 兜底）
4. P2-14 两进程冻结防线：bridge_a 缓存盒 → 独立 bridge 进程写盘（mtime
   重置）→ box_a 写入触发 invalidate+reload → 事件集合完整无同 id 脏行
5. 负例：无外部写 → events() 缓存复用（store.events 读盘计数不增长），
   连续 put_fact 不误触发 invalidate

运行
----
    python3 scripts/f3_freshness_test.py
    python3 -m pytest scripts/f3_freshness_test.py -v
"""

from __future__ import annotations

import json
import os
import shutil
import stat
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

from loomdb import Bridge, FileStore, LoomBox  # noqa: E402

MOONRUN_CANDIDATES = [
    shutil.which("moonrun"),
    Path.home() / ".moon" / "bin" / "moonrun",
]
WASM_CANDIDATES = [
    REPO / "_build/wasm/release/build/cmd/bridge/bridge.wasm",
    REPO / "dist/loombox-bridge.wasm",
]


def _make_bridge(tmp: Path) -> Bridge | None:
    moonrun = next((c for c in MOONRUN_CANDIDATES if c and Path(c).exists()), None)
    wasm = next((c for c in WASM_CANDIDATES if c.exists()), None)
    if moonrun is None or wasm is None:
        return None
    wrapper = tmp / "loombox-bridge-wrapper.sh"
    wrapper.parent.mkdir(parents=True, exist_ok=True)
    wrapper.write_text(
        f"#!/bin/sh\nexec '{Path(moonrun).resolve()}' '{wasm.resolve()}' \"$@\"\n",
        encoding="utf-8",
    )
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IEXEC)
    return Bridge(path=wrapper)


def _events_jsonl(box: LoomBox) -> list[dict]:
    """events() 原文解析为事件 dict 列表（跳过 LOOMDB1 头等非 JSON 行）。"""
    out: list[dict] = []
    for line in box.events().splitlines():
        line = line.strip()
        if line.startswith("{"):
            out.append(json.loads(line))
    return out


def _event_ids(box: LoomBox) -> set[str]:
    return {event["id"] for event in _events_jsonl(box)}


def _reset_mtime_ns(path: Path, ns: int) -> None:
    """把文件 mtime 重置为 ns（atime 保持现值）——模拟粒度受限 FS 的
    同秒盲区：外部真实写盘后 mtime 看起来未变。"""
    st = os.stat(path)
    os.utime(path, ns=(st.st_atime_ns, ns))


def _mtime_ns_before(path: Path) -> int:
    return os.stat(path).st_mtime_ns


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="f3-freshness-"))
    bridge = _make_bridge(tmp)
    if bridge is None:
        print("SKIP: moonrun/wasm 产物缺失（F3 验证路径不可用）")
        shutil.rmtree(tmp, ignore_errors=True)
        return 0

    checks: list[tuple[str, bool]] = []
    try:
        task = "f3-fresh"
        box_a = LoomBox.create(task, agent="agent:a", root=tmp, bridge=bridge)
        events_path = tmp / task / "events.jsonl"
        assert events_path.exists(), "盘面 events.jsonl 应存在"

        # ── 场景 1：同秒追加漏检（size 分量）────────────────────
        # box_a 缓存 → 外部进程（独立 bridge 进程）同秒追加 → mtime 重置
        # 为写前值（模拟 1s 粒度 FS：mtime 不变）→ 仅 size 变。
        box_a.events()  # 填充缓存
        bridge_b = _make_bridge(tmp / "b")
        assert bridge_b is not None
        box_b = LoomBox.open(task, agent="agent:b", root=tmp, bridge=bridge_b)
        mtime_before = _mtime_ns_before(events_path)
        box_b.fact("ext", "key", "v1")
        _reset_mtime_ns(events_path, mtime_before)
        fresh = box_a.events()
        checks.append(("场景1 同秒追加（mtime 重置+size 变）→ 感知",
                       any(e.get("subject") == "ext" for e in _events_jsonl(box_a)) and "v1" in fresh))

        # ── 场景 2：tmp+rename 替换，仅 ino 变（ino 分量）──────────
        # size 等长改写、mtime 设回旧值、rename 替换（ino 变）——
        # 旧方案（纯 mtime）size+mtime 双同必漏检。
        size_before = os.stat(events_path).st_size
        mtime_before = _mtime_ns_before(events_path)
        tmp_copy = events_path.with_suffix(".jsonl.f3tmp")
        shutil.copyfile(events_path, tmp_copy)
        tmp_copy.write_text(tmp_copy.read_text(encoding="utf-8").replace('"v1"', '"v9"'),
                            encoding="utf-8")
        assert tmp_copy.stat().st_size == size_before, "等长改写应保持 size 不变"
        st = os.stat(events_path)
        os.utime(tmp_copy, ns=(st.st_atime_ns, mtime_before))
        os.replace(tmp_copy, events_path)
        fresh = box_a.events()
        checks.append(("场景2 tmp+rename 替换（size/mtime 不变仅 ino 变）→ 感知",
                       "v9" in fresh and '"v1"' not in fresh))

        # ── 场景 3：原地等长覆盖（mtime_ns 分量）──────────────────
        # size/ino 不变、mtime_ns 变（ext4 纳秒粒度必变）。
        ino_before = os.stat(events_path).st_ino
        mtime_before = _mtime_ns_before(events_path)
        text = events_path.read_text(encoding="utf-8")
        assert '"v9"' in text
        events_path.write_text(text.replace('"v9"', '"v7"'), encoding="utf-8")
        assert os.stat(events_path).st_size == size_before
        assert os.stat(events_path).st_ino == ino_before, "原地写回应保持 ino 不变"
        fresh = box_a.events()
        checks.append(("场景3 原地等长覆盖（size/ino 不变 mtime_ns 变）→ 感知",
                       "v7" in fresh))

        # ── 场景 4：P2-14 两进程冻结防线 ──────────────────────────
        # bridge_a 缓存盒 → box_b 独立进程写盘（mtime 重置）→ box_a 写入
        # 必须触发 invalidate+reload：事件集合完整、无同 id 脏行。
        box_a.fact("s1", "p", "x")  # bridge_a 缓存 + 盘面 s1
        mtime_before = _mtime_ns_before(events_path)
        box_b.fact("ext2", "key", "v2")  # 外部进程写盘
        _reset_mtime_ns(events_path, mtime_before)
        box_a.fact("s2", "p", "y")  # P2-14：指纹变化 → invalidate+reload
        ids = _event_ids(box_a)
        events_all = _events_jsonl(box_a)
        subjects = {e.get("subject") for e in events_all}
        checks.append(("场景4 P2-14 防线：外部写后 box_a 写入事件集合完整",
                       {"s1", "ext", "ext2", "s2"} <= subjects))
        checks.append(("场景4 P2-14 防线：无同 id 脏行",
                       len(events_all) == len({e["id"] for e in events_all})))

        # ── 场景 5：负例——无外部写不误触发 ──────────────────────
        read_calls: list[int] = []
        orig_events = FileStore.events

        def counting_events(self, task: str) -> str:  # noqa: ANN001
            read_calls.append(1)
            return orig_events(self, task)

        FileStore.events = counting_events
        try:
            box_a.events()  # 预热（可能读盘，场景 4 reload 已填缓存则零读盘）
            read_calls.clear()
            box_a.events()  # 指纹未变 → 必复用缓存，零读盘
        finally:
            FileStore.events = orig_events
        checks.append(("场景5 负例：events() 缓存复用（指纹未变零读盘）",
                       len(read_calls) == 0))
        box_a.fact("s3", "p", "z")
        box_a.fact("s4", "p", "w")  # 无外部写 → 不误 invalidate，正常写入
        subjects = {e.get("subject") for e in _events_jsonl(box_a)}
        checks.append(("场景5 负例：连续 fact 写入正常（无误触发）",
                       {"s3", "s4"} <= subjects))

        for name, ok in checks:
            print(f"  {'✅' if ok else '❌'} {name}")
        failed = [name for name, ok in checks if not ok]
        if failed:
            print(f"\nF3 验收结果：FAILED（{len(failed)} 项未达）")
            return 1
        print("\nF3 验收结果：ALL PASS")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
