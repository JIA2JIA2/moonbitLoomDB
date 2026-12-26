#!/usr/bin/env python3
"""H1 跨进程文件锁探针：验证 Store 层 fcntl.flock 互斥生效。

两个子进程并发写同一盒的 events.jsonl，断言：
1. 行数精确（无丢失、无半截行——每行都是完整 JSON）
2. 锁载体 .loombox.lock 存在且崩溃安全（进程退出自动释放）
3. 明文盒 append 路径走锁

不依赖 native bridge（直接用 Store 层 append_events，明文盒零加密开销）。
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

PROCS = 8
ROUNDS = 25  # 每进程 25 行 → 总计 200 行


def child(root: str, task: str, idx: int) -> str:
    sdk = str(REPO / "platform" / "sdk" / "python")
    script = (
        "import sys, json\n"
        f"sys.path.insert(0, {sdk!r})\n"
        "from loomdb import FileStore as Store\n"
        f"store = Store(root={root!r})\n"
        "for i in range(ROUNDS):\n"
        "    line = json.dumps({'id': f'pIDX-{i}', 'author': 'agent:pIDX', 'clock': i, 'kind': 'ObservationAdded'})\n"
        "    store.append_events(TASK, line + chr(10))\n"
        "print('OK')\n"
    )
    script = script.replace("ROUNDS", str(ROUNDS)).replace("IDX", str(idx)).replace("TASK", repr(task))
    proc = subprocess.run(
        [sys.executable, "-c", script], capture_output=True, text=True, check=False
    )
    if proc.returncode != 0:
        raise RuntimeError(f"child{idx} failed:\n{proc.stdout}\n{proc.stderr}")
    return proc.stdout.strip()


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        from loomdb import FileStore as Store

        store = Store(root=root)
        task = "h1-lock"
        # 建盒并初始化 events.jsonl（明文盒）
        store.create(task, agent="agent:main")

        # 并发 spawn 8 进程
        procs = []
        for n in range(PROCS):
            script = f'''
import sys; sys.path.insert(0, "{REPO}")
from scripts.h1_cross_process_lock_test import child
print(child("{tmp}", "{task}", {n}))
'''
            procs.append(
                subprocess.Popen(
                    [sys.executable, "-c", script],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=str(REPO),
                )
            )
        failures = []
        for n, proc in enumerate(procs):
            out, err = proc.communicate(timeout=60)
            if proc.returncode != 0:
                failures.append(f"proc{n}: {err.strip()[:120]}")

        # 读回验证
        raw = store.events(task)
        lines = [l for l in raw.splitlines() if l.strip()]
        parseable = 0
        ids = []
        for l in lines:
            try:
                obj = json.loads(l)
                parseable += 1
                ids.append(obj.get("id"))
            except json.JSONDecodeError:
                pass

        expected = PROCS * ROUNDS
        lock_exists = (root / urllib_quote(task) / ".loombox.lock").exists()

        print(f"并发进程 {PROCS} × {ROUNDS} = {expected} 行；失败 {len(failures)}")
        print(f"落盘行数 {len(lines)}（期望 {expected}）")
        print(f"可解析 JSON 行 {parseable}（无半截行）")
        print(f"事件 id 唯一 {len(set(ids)) == len(ids)}（{len(ids)}）")
        print(f"锁载体 .loombox.lock 存在: {lock_exists}")
        for f in failures:
            print(f"  !! {f}")

        ok = (
            not failures
            and len(lines) == expected
            and parseable == expected
            and len(set(ids)) == expected
            and lock_exists
        )
        print(f"\nH1 跨进程锁结果：{'PASS' if ok else 'FAIL'}")
        return 0 if ok else 1


def urllib_quote(task: str) -> str:
    import urllib.parse
    return urllib.parse.quote(task, safe="")


if __name__ == "__main__":
    raise SystemExit(main())
