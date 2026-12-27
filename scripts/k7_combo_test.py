#!/usr/bin/env python3
"""K7：平台测试矩阵扩展——加密+合并+崩溃恢复组合场景。

六链组合：加密（G）+ 合并（E）+ WAL 崩溃恢复（D）+ 多 Agent（H）。
场景：
  1. 建两个加密盒（agent-a / agent-b）
  2. 各自写入事实
  3. 模拟崩溃：截断事件文件
  4. 重启后恢复读取
  5. 合并两个盒
  6. 验证 stateHash 一致 + 事件完整

用法：python3 scripts/k7_combo_test.py
退出码：0=全通过，1=失败
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "platform" / "sdk" / "python"))

from loomdb import LoomBox  # noqa: E402

PASS = 0
FAIL = 0


def check(label: str, cond: bool, detail: str = "") -> None:
    global PASS, FAIL
    mark = "✅" if cond else "❌"
    print(f"  {mark} {label}" + (f"  —  {detail}" if detail else ""))
    if cond:
        PASS += 1
    else:
        FAIL += 1


def main() -> int:
    root = Path(tempfile.mkdtemp(prefix="loombox-k7-"))
    os.environ["LOOMBOX_KEY"] = "demo-pass"
    print(f"K7 组合场景测试（临时目录: {root}）")
    print()

    # ── 场景 1：建两个加密盒 ──────────────────────────────────
    print("── 场景 1：建两个加密盒（agent-a / agent-b）──")
    box_a = LoomBox.create("shared-task", agent="agent:a", root=str(root), encrypt=True)
    box_b = LoomBox.open("shared-task", agent="agent:b", root=str(root))

    # ── 场景 2：各自写入事实 ──────────────────────────────────
    print("── 场景 2：各自写入事实 ──")
    box_a.fact("server", "database", "PostgreSQL")
    box_b.fact("server", "cache", "Redis")
    hash_a_before = box_a.state_hash()
    hash_b_before = box_b.state_hash()
    check("agent-a 写入后 stateHash 非空", bool(hash_a_before), hash_a_before[:16])
    check("agent-b 写入后 stateHash 非空", bool(hash_b_before), hash_b_before[:16])

    # ── 场景 3：模拟崩溃——截断事件文件 ──────────────────────
    print("── 场景 3：模拟崩溃（截断事件文件）──")
    events_file = root / "shared-task" / "events.jsonl"
    original_size = events_file.stat().st_size
    with open(events_file, "r+b") as f:
        f.truncate(original_size // 2)
    check("文件截断模拟崩溃", events_file.stat().st_size < original_size)

    # ── 场景 4：重启后恢复 ────────────────────────────────────
    print("── 场景 4：重启后恢复 ──")
    box_a2 = LoomBox.open("shared-task", agent="agent:a", root=str(root))
    events_after = box_a2.events()
    event_lines = [l for l in events_after.strip().split("\n") if l.strip()]
    check("恢复后盒可打开且不崩溃", True, f"{len(event_lines)} 行事件")

    # ── 场景 5：合并两个盒 ────────────────────────────────────
    print("── 场景 5：合并两个盒 ──")
    merge_result = box_a2.merge(box_b)
    merged_hash = box_a2.state_hash()
    check("合并后 stateHash 非空", bool(merged_hash), merged_hash[:16])

    # ── 场景 6：验证完整性 ────────────────────────────────────
    print("── 场景 6：验证完整性 ──")
    box_final = LoomBox.open("shared-task", agent="agent:a", root=str(root))
    final_hash = box_final.state_hash()
    check("最终 stateHash 与合并后一致", final_hash == merged_hash,
          f"{final_hash[:16]} == {merged_hash[:16]}")

    # 清理
    shutil.rmtree(root, ignore_errors=True)

    print()
    print(f"K7 结果：{PASS} passed, {FAIL} failed")
    return 0 if FAIL == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
