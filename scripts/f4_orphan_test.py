#!/usr/bin/env python3
"""F4 孤儿进程治理测试：EOF 自杀窗口 env 化 + 孤儿回收可观测验证。

设计
----
真实 bridge 端到端（wasm MVP 产物 + moonrun wrapper，D5/F3 同款验证路径）。
产物/运行时缺失时 skip，不阻塞其他环境的套件运行。

plan.md F4 验收：无孤儿进程；异常退出可自动恢复。前者由本探针断言
（宿主死亡 → bridge 自杀窗口内退出）；后者由 scripts/crash_recovery_probe.py
混沌探针覆盖（kill bridge → SDK respawn → 状态一致），不重复造轮子。

覆盖
----
1. 孤儿自杀（env 加速）：宿主发 1 请求后 close stdin（模拟 kill -9/崩溃
   ——内核关闭 pipe 写端等价）→ LOOMBOX_BRIDGE_EOF_MAX=2 → bridge ~2s
   自杀（默认 60s 太慢无法验证，env 化是本条目加固点）
2. 优雅回收通道：宿主发 exit 行（SDK close()/idle timer 的路径）→
   立即退出不挂——宿主主动回收零孤儿
3. 宿主存活不误杀：stdin 保持打开（persistent 语义）超过自杀窗口 →
   bridge 仍活且第二请求正常应答 → exit 优雅退出
4. 默认阈值回退：无 env 时默认 60 生效——close stdin 后短窗口内不自杀
   （等 3s 仍活，验证 env 缺省路径），随后 kill 清理

残余登记（平台限制，非回归）：moonrun/wasm 下「从未有数据的关闭管道」
read_until 不返回 None（写入过数据后关闭则正常返回 EOF——场景 1/3/4
实测），内核裸调防挂分支（!served && slept_forever）在 wasm 平台不生效；
native 平台 stdin EOF 正常返回 None 时该分支生效。宿主侧防线（SDK
close() 发 exit 行 + idle timer 30s）覆盖主动回收路径，裸调（无宿主
清理）挂住属可接受残余。

运行
----
    python3 scripts/f4_orphan_test.py
    python3 -m pytest scripts/f4_orphan_test.py -v
"""

from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

MOONRUN_CANDIDATES = [
    shutil.which("moonrun"),
    Path.home() / ".moon" / "bin" / "moonrun",
]
WASM_CANDIDATES = [
    REPO / "_build/wasm/release/build/cmd/bridge/bridge.wasm",
    REPO / "dist/loombox-bridge.wasm",
]


def _make_wrapper(tmp: Path) -> Path | None:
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
    return wrapper


def _spawn(wrapper: Path, eof_max: int | None = None) -> subprocess.Popen:
    env = dict(os.environ)
    if eof_max is not None:
        env["LOOMBOX_BRIDGE_EOF_MAX"] = str(eof_max)
    return subprocess.Popen(
        [str(wrapper)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        env=env,
        cwd=tmp_root,
    )


def _request(proc: subprocess.Popen, payload: str, timeout: float = 10.0) -> str:
    """发一行请求并读一行响应（进程死/超时返回空串兜底防挂）。"""
    assert proc.stdin is not None and proc.stdout is not None
    proc.stdin.write(payload + "\n")
    proc.stdin.flush()
    deadline = time.monotonic() + timeout
    while True:
        line = proc.stdout.readline()
        if line:
            return line.strip()
        if proc.poll() is not None or time.monotonic() > deadline:
            return ""


def _wait_exit(proc: subprocess.Popen, timeout: float) -> bool:
    """轮询进程退出（EOF 自杀窗口 + moonrun 启动余量）。"""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return True
        time.sleep(0.1)
    return proc.poll() is not None


tmp_root = ""  # 探针工作目录（_spawn 的 cwd）

checks: list[tuple[str, bool]] = []


def main() -> int:
    global tmp_root
    tmp = Path(tempfile.mkdtemp(prefix="f4-orphan-"))
    tmp_root = str(tmp)
    wrapper = _make_wrapper(tmp)
    if wrapper is None:
        print("SKIP: moonrun/wasm 产物缺失（F4 验证路径不可用）")
        shutil.rmtree(tmp, ignore_errors=True)
        return 0

    try:
        # ── 场景 1：孤儿自杀（LOOMBOX_BRIDGE_EOF_MAX=2 加速）────────
        proc = _spawn(wrapper, eof_max=2)
        response = _request(proc, '{"op":"ping"}')  # 未知 op → 错误响应也算已服务
        served = response != ""
        proc.stdin.close()  # 模拟宿主死亡（kill -9 内核关闭 pipe 写端等价）
        exited = _wait_exit(proc, timeout=8.0)
        checks.append(("场景1 孤儿自杀：宿主死亡 EOF_MAX=2 → ~2s 退出",
                       served and exited))

        # ── 场景 2：优雅回收通道（exit 行 = SDK close()/idle timer 路径）
        proc = _spawn(wrapper)
        _request(proc, '{"op":"ping"}')
        proc.stdin.write("exit\n")
        proc.stdin.flush()
        proc.stdin.close()
        exited = _wait_exit(proc, timeout=8.0)
        checks.append(("场景2 优雅回收：exit 行 → 立即退出（宿主主动回收零孤儿）",
                       exited))

        # ── 场景 3：宿主存活不误杀（stdin 打开 = persistent 语义）──
        proc = _spawn(wrapper, eof_max=2)
        _request(proc, '{"op":"ping"}')
        time.sleep(4.0)  # 超过 EOF_MAX=2 自杀窗口
        alive = proc.poll() is None
        response = _request(proc, '{"op":"ping"}')  # 第二请求仍应答
        proc.stdin.write("exit\n")
        proc.stdin.flush()
        proc.stdin.close()
        exited = _wait_exit(proc, timeout=8.0)
        checks.append(("场景3 宿主存活不误杀：超窗口仍活且正常应答",
                       alive and response != "" and exited))

        # ── 场景 4：默认阈值回退（无 env → 默认 60 不被 2s 窗口杀）─
        proc = _spawn(wrapper)  # 无 LOOMBOX_BRIDGE_EOF_MAX
        _request(proc, '{"op":"ping"}')
        proc.stdin.close()
        time.sleep(3.0)  # 若 env 缺省被误读为 2，此刻应已退出
        still_alive = proc.poll() is None
        proc.kill()
        proc.wait(timeout=5)
        checks.append(("场景4 默认阈值回退：无 env 时 3s 内不自杀（默认 60 生效）",
                       still_alive))

        for name, ok in checks:
            print(f"  {'✅' if ok else '❌'} {name}")
        failed = [name for name, ok in checks if not ok]
        if failed:
            print(f"\nF4 验收结果：FAILED（{len(failed)} 项未达）")
            return 1
        print("\nF4 验收结果：ALL PASS")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
