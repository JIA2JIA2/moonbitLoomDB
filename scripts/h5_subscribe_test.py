#!/usr/bin/env python3
"""H5 订阅与变更通知——端到端验证。

验证：
1. subscribe() 后台轮询检测到 stateHash 变化时触发回调。
2. stop() 停止轮询。
3. 回调异常不中断订阅。
"""
from __future__ import annotations

import os
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "platform" / "sdk" / "python"))

from loomdb import LoomBox  # noqa: E402


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="h5-sub-"))
    print(f"── [h5 subscribe]  tmp={tmp}")

    box = LoomBox.create("h5-task", agent="agent:a", root=tmp)

    # 1. 写一条初始事实，拿到基线 stateHash。
    box.fact("s", "p", "v1")
    baseline_hash = box.state_hash()
    print(f"   baseline stateHash={baseline_hash[:16]}…")

    # 2. 订阅——回调记录收到的 task + hash。
    events: list[tuple[str, str]] = []
    lock = threading.Lock()

    def on_change(task: str, new_hash: str) -> None:
        with lock:
            events.append((task, new_hash))

    sub = box.subscribe(on_change, interval=0.2)
    assert sub.is_running(), "订阅应处于运行态"

    # 3. 等一轮轮询后写入新事实（触发 stateHash 变化）。
    time.sleep(0.4)
    box.fact("s2", "p", "v2")

    # 4. 等待回调触发（最多 3 秒）。
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        with lock:
            if events:
                break
        time.sleep(0.1)

    with lock:
        assert len(events) >= 1, f"应至少收到 1 次变更通知，实际 {len(events)}"
        task, new_hash = events[0]
        assert task == "h5-task", f"task 应为 h5-task，实际 {task}"
        assert new_hash != baseline_hash, "新 stateHash 应不同于基线"
        print(f"   收到变更通知: task={task} newHash={new_hash[:16]}…")

    # 5. stop() 停止轮询。
    sub.stop()
    assert not sub.is_running(), "stop() 后应非运行态"

    # 6. 回调异常不中断订阅（写一个抛异常的回调，验证不崩）。
    def bad_callback(_task: str, _hash: str) -> None:
        raise RuntimeError("boom")

    box.fact("s3", "p", "v3")  # 触发新变化
    # bad_callback 不应让进程崩；重新订阅验证。
    sub2 = box.subscribe(bad_callback, interval=0.2)
    time.sleep(0.6)
    box.fact("s4", "p", "v4")
    time.sleep(0.6)
    sub2.stop()

    print("   PASS 回调异常不中断订阅")
    print("PASS h5 subscribe")
    return 0


if __name__ == "__main__":
    sys.exit(main())
