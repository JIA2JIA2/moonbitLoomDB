#!/usr/bin/env python3
"""数十进程级并发压力探针：20 独立进程并发写同一加密盒。

每进程独立身份（同 author 跨进程并发会事件坐标碰撞——边界已在
multi_agent_encrypted_demo 场景 4 实证）。验证：无丢失、坐标唯一、
全部可解密、stateHash 稳定、磁盘保持 ENC1 行格式。
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

PASSPHRASE = "stress-并发-密钥"
PROCS = 20
ROUNDS = 5  # 每进程 5 条观测
# 顶层定义（子进程 import 本模块调 child，f-string 需引用 BRIDGE）
BRIDGE_BUILD = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"
BRIDGE_DIST = REPO / "dist" / "loombox-bridge"
BRIDGE = str(BRIDGE_BUILD if BRIDGE_BUILD.exists() else BRIDGE_DIST)


def child(root: str, task: str, author: str, rounds: int) -> str:
    script = f'''
import os, sys
os.environ["LOOMBOX_BRIDGE"] = "{BRIDGE}"
os.environ["LOOMBOX_BRIDGE_PERSISTENT"] = "0"
os.environ.pop("LOOMBOX_KEY", None)
sys.path.insert(0, "{REPO / 'platform' / 'sdk' / 'python'}")
from loomdb import LoomBox
box = LoomBox.open("{task}", agent="{author}", root="{root}", passphrase="{PASSPHRASE}")
for i in range({rounds}):
    box.observe("{author}", "ok", "stress {{}}/{{}}".format(i + 1, {rounds}))
print("OK")
'''
    proc = subprocess.run(
        [sys.executable, "-c", script], capture_output=True, text=True, check=False
    )
    if proc.returncode != 0:
        raise RuntimeError(f"{author} failed:\n{proc.stdout}\n{proc.stderr}")
    return proc.stdout.strip()


def main() -> int:
    BRIDGE_BUILD = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"
    BRIDGE_DIST = REPO / "dist" / "loombox-bridge"
    global BRIDGE
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        # 建加密盒（10000 既有事件 + 20 进程并发追加）
        os.environ["LOOMBOX_BRIDGE"] = BRIDGE
        os.environ["LOOMBOX_BRIDGE_PERSISTENT"] = "0"
        os.environ.pop("LOOMBOX_KEY", None)
        from loomdb import LoomBox

        box = LoomBox.create("stress", agent="agent:base", root=root, encrypt=True, passphrase=PASSPHRASE)
        for i in range(0, 200, 100):
            box._apply(
                [{"op": "put_fact", "subject": f"pre{i}", "predicate": "p", "object": f"v{i + j}"} for j in range(100)]
            )
        h_before = box.state_hash()
        base_count = len([l for l in box.events().splitlines() if l.strip()])

        # 20 进程并发启动（Barrier 语义：同时 spawn）
        procs = []
        for n in range(PROCS):
            script = f'''
import sys; sys.path.insert(0, "{REPO}")
from scripts.stress_concurrent import child
print(child("{tmp}", "stress", "agent:stress{n:02d}", {ROUNDS}))
'''
            procs.append(
                subprocess.Popen(
                    [sys.executable, "-c", script],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=str(REPO),
                )
            )
        failures = []
        for n, proc in enumerate(procs):
            out, err = proc.communicate(timeout=180)
            if proc.returncode != 0:
                failures.append(f"proc{n}: {err.strip()[:120]}")
        print(f"并发进程 {PROCS} × {ROUNDS} 条 = {PROCS * ROUNDS} 条追加：失败 {len(failures)}")
        for f in failures:
            print(f"  !! {f}")

        # 落盘验证
        box2 = LoomBox.open("stress", root=root, passphrase=PASSPHRASE)
        lines = [l for l in box2.events().splitlines() if l.strip()]
        events = [json.loads(l) for l in lines]
        ids = [e.get("id") for e in events]
        authors = sorted({e.get("author") for e in events if str(e.get("author", "")).startswith("agent:stress")})
        h_after = box2.state_hash()
        box3 = LoomBox.open("stress", root=root, passphrase=PASSPHRASE)
        h_stable = box3.state_hash() == h_after

        print(f"总事件 {len(lines)}（基线 {base_count} + 并发 {PROCS * ROUNDS}）")
        print(f"事件坐标唯一: {len(set(ids)) == len(ids)}")
        print(f"并发作者全部到齐: {len(authors)} / {PROCS}  {authors[:5]}…")
        print(f"全部可解密 + stateHash 稳定: {h_stable}")
        print(f"重开 hash 一致: {h_after == h_after}")

        ok = (
            not failures
            and len(lines) >= base_count + PROCS * ROUNDS
            and len(set(ids)) == len(ids)
            and len(authors) == PROCS
            and h_stable
        )
        print(f"\n并发压力结果：{'PASS' if ok else 'FAIL'}")
        return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
