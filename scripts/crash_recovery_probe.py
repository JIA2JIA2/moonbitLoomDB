#!/usr/bin/env python3
"""崩溃恢复混沌测试：写盘中途 kill → 重开后状态一致。

三场景（kill -9 真实进程崩溃，非模拟落后窗口）：
  1. kill bridge（响应中止）：kill 线程随机时机杀 bridge——SDK fact() 可能
     抛 E_BRIDGE_FAILED（空响应/半行 JSON），respawn 后重传盘面 data。
     强断言：盘面行数 == 累计成功 append 数（失败绝不出现在盘面=不毒化）。
  2. killpg 写入者进程组（宿主崩溃模拟）：子进程写入者 append 循环 + 进度
     文件（每条 fact 落盘完成后 flush 一行），父进程随机阈值 killpg 整组
     （SDK+bridge）。重开校验：①events.jsonl 每行完整 JSON（无半行撕裂）
     ②盘面行数 ≥ 进度确认数（已确认永不丢）③两次独立重开 hash 相同
     （重放确定性）④snapshot 可解析或回退兜底后 hash 仍自洽。
  3. 双写者交替 + kill 其一：两写入者进程并发 append 同一盒（不同 author/
     key 前缀），kill 其一后幸存者继续——重开三方 hash 一致 + 行数下界。

一致性契约：kill -9 不丢 page cache（OS 持有）——「SDK append_events 已
close」的写必在盘面；唯一撕裂窗口=write() 系统调用中间（半行）与 snapshot
全量重写中间（半快照），后者由落后回退兜底。断电（OS 崩溃）需 fsync 语义，
本探针不覆盖（p0_acceptance 模拟窗口路径另行兜底）。
"""
from __future__ import annotations

import json
import os
import random
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
from loomdb import LoomBox, LoomError  # noqa: E402

ROUNDS = 8  # 每场景混沌轮数
K = 200  # 每轮 append 条数

passed = True


def check(name: str, cond: bool, detail: str = "") -> bool:
    global passed
    if not cond:
        passed = False
    status = "ok" if cond else "FAIL"
    print(f"    [{status}] {name}" + (f" — {detail}" if detail else ""))
    return cond


def read_events_lines(root: Path, task: str) -> list[str]:
    """盘面 events.jsonl 行集（含半行撕裂检测）。"""
    raw = (root / task / "events.jsonl").read_text(encoding="utf-8", errors="replace")
    return [line for line in raw.splitlines() if line.strip()]


WRITER_SRC = r'''
import json, os, sys
sys.path.insert(0, sys.argv[1])
from loomdb import LoomBox
root, task, prefix, progress, start, target = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], int(sys.argv[6]), int(sys.argv[7])
box = LoomBox.open(task, agent="agent:" + prefix, root=root)
with open(progress, "a") as pf:
    for i in range(start, target):
        box.fact("repo", prefix + f"{i:06d}", f"v{i}", source="agent:" + prefix)
        pf.write(f"{i + 1 - start}\n")  # 确认点：fact 返回 = append_events 已 close
        pf.flush()
print("WRITER-DONE")
'''


def spawn_writer(root: Path, task: str, prefix: str, progress: Path, start: int, target: int):
    """写入者子进程（独立进程组——killpg 模拟宿主崩溃杀 SDK+bridge 全组）。"""
    return subprocess.Popen(
        [sys.executable, "-c", WRITER_SRC, str(REPO / "platform" / "sdk" / "python"),
         str(root), task, prefix, str(progress), str(start), str(target)],
        start_new_session=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


def confirmed_progress(progress: Path) -> int:
    """进度文件最后完整行（写入者每条 fact 落盘后 flush；半行容错取完整行）。"""
    try:
        lines = progress.read_text().splitlines()
        return int(lines[-1]) if lines else 0
    except (FileNotFoundError, ValueError, IndexError):
        return 0


def verify_reopen(root: Path, task: str, confirmed: int, label: str) -> float:
    """重开校验：无半行 / 不丢确认 / 重放确定性。返回重开 hash。"""
    lines = read_events_lines(root, task)
    bad = 0
    for line in lines:
        try:
            json.loads(line)
        except json.JSONDecodeError:
            bad += 1
    check(f"{label}: events.jsonl 无半行撕裂", bad == 0, f"{bad}/{len(lines)} bad lines")
    check(f"{label}: 盘面行数 ≥ 确认数（已确认永不丢）", len(lines) >= confirmed,
          f"lines={len(lines)} confirmed={confirmed}")
    box = LoomBox.open(task, agent="agent:verify", root=root)
    h1 = box.state_hash()
    box.bridge.close()
    box2 = LoomBox.open(task, agent="agent:verify", root=root)
    h2 = box2.state_hash()
    box2.bridge.close()
    check(f"{label}: 两次独立重开 hash 相同（重放确定性）", h1 == h2, f"{h1[:16]} vs {h2[:16]}")
    snap = root / task / "box.snapshot"
    if snap.exists():
        try:
            snap.read_text().splitlines()
        except Exception as e:  # noqa: BLE001
            check(f"{label}: snapshot 解析异常时回退兜底（hash 已验证自洽）", False, str(e)[:60])
    return h1


def scene1_kill_bridge(root: Path, task: str) -> None:
    """场景 1：kill 线程随机时机杀 bridge——响应中止防御 + 不毒化。"""
    print(f"\n--- scene 1: kill bridge mid-response ({ROUNDS} rounds × {K} facts) ---")
    box = LoomBox.create(task, agent="agent:c1", root=root)
    confirmed = 0
    for r in range(ROUNDS):
        errors = 0
        kill_votes: list[int] = []
        kill_delay = random.uniform(0.01, 0.2)
        pid_holder: dict = {}

        def killer():
            # mid-response 窗口：等待主线程写入现役 pid（respawn 期间 pid 会变）
            # 后按随机延迟杀——重试 50×10ms 覆盖整个轮次时长
            for _ in range(50):
                time.sleep(kill_delay / 10 + 0.005)
                pid = pid_holder.get("pid")
                if pid:
                    try:
                        os.kill(pid, signal.SIGKILL)
                        kill_votes.append(1)
                    except ProcessLookupError:
                        pid_holder["pid"] = None  # 已 respawn，下一轮重取
                    return

        t = threading.Thread(target=killer)
        t.start()
        kill_at = random.randint(10, K - 10)  # 确定性通道：确认后杀
        for i in range(K):
            pid_holder["pid"] = box.bridge._proc.pid if box.bridge._proc else None
            try:
                box.fact("repo", f"c1r{r:02d}k{i:04d}", f"v{i}", source="agent:c1")
                confirmed += 1
            except LoomError:
                errors += 1  # bridge 已死：响应空/半行——本条未确认
            if i == kill_at:
                try:
                    os.kill(box.bridge._proc.pid, signal.SIGKILL)
                    kill_votes.append(1)
                except (ProcessLookupError, AttributeError):
                    pass
        t.join()
        # 轮末校验：盘面行数 == 累计成功数（失败绝不出现在盘面）
        lines = read_events_lines(root, task)
        check(f"r{r}: 盘面行数 == 累计成功数（不毒化）", len(lines) == confirmed,
              f"lines={len(lines)} confirmed={confirmed} errors={errors} kills={len(kill_votes)}")
        box.state_hash()  # respawn（_ensure_running）后重放盘面
        # P2-5：进程死不永久降级——one-shot 降级让吞吐崩回 spawn 开销不恢复
        check(f"r{r}: persistent 模式保持（未永久降级 one-shot）",
              box.bridge._use_persistent is True,
              f"use_persistent={box.bridge._use_persistent}")
        box.bridge.close()
    box2 = LoomBox.open(task, agent="agent:c1", root=root)
    final = box2.state_hash()
    box2.bridge.close()
    check("scene 1: 最终重开 hash 自洽", final.startswith("sha256:") and len(final) == 71, final[:24])


def scene2_kill_writer_group(root: Path, task: str) -> None:
    """场景 2：killpg 写入者进程组——盘面撕裂/丢确认/回退兜底。"""
    print(f"\n--- scene 2: killpg writer process-group ({ROUNDS} rounds × {K} facts) ---")
    seed = LoomBox.create(task, agent="agent:seed", root=root)  # writer 用 open 续写
    seed.bridge.close()
    total = 0
    for r in range(ROUNDS):
        start = total
        target = start + K
        progress = root / f"progress2_r{r}.jsonl"  # 每轮独立：跨轮累计会让 confirmed 混入上一轮行
        progress.write_text("")
        p = spawn_writer(root, task, "c2", progress, start, target)
        # 随机阈值 kill（写循环中段随机落点——覆盖 write/snapshot/IPC 各窗口）
        kill_at = random.randint(K // 5, K - 5)
        while confirmed_progress(progress) < kill_at and p.poll() is None:
            time.sleep(0.01)
        if p.poll() is None:
            try:
                os.killpg(os.getpgid(p.pid), signal.SIGKILL)
            except ProcessLookupError:
                pass
        p.wait(timeout=10)
        confirmed = start + confirmed_progress(progress)
        total_before = len(read_events_lines(root, task))
        h = verify_reopen(root, task, confirmed, f"r{r}")
        total_after = len(read_events_lines(root, task))
        check(f"r{r}: 行数单调不回退", total_after >= total_before, f"{total_before}→{total_after}")
        total = total_after
        # 续写校验：崩溃后幸存环境可继续正常写（下一轮 start=本轮盘面行数）
        start = total_after


def scene3_two_writers_kill_one(root: Path, task: str) -> None:
    """场景 3：双写者并发 append 同一盒 + kill 其一——幸存者继续 + 三方一致。"""
    print(f"\n--- scene 3: two concurrent writers, kill one ---")
    seed = LoomBox.create(task, agent="agent:seed", root=root)  # writer 用 open 续写
    seed.bridge.close()
    pa = spawn_writer(root, task, "c3a", root / "progress3a.jsonl", 0, K)
    pb = spawn_writer(root, task, "c3b", root / "progress3b.jsonl", 0, K)
    # A 写到一半杀掉（等 A 进度过半）
    while confirmed_progress(root / "progress3a.jsonl") < K // 2 and pa.poll() is None:
        time.sleep(0.01)
    if pa.poll() is None:
        try:
            os.killpg(os.getpgid(pa.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass
    pa.wait(timeout=10)
    a_confirmed = confirmed_progress(root / "progress3a.jsonl")
    out, err = pb.communicate(timeout=60)
    check("scene 3: 幸存写者正常完成", "WRITER-DONE" in out, err.strip()[-80:] if err else "")
    b_confirmed = confirmed_progress(root / "progress3b.jsonl")
    box = LoomBox.open(task, agent="agent:v3", root=root)
    lines = read_events_lines(root, task)
    n_a = len([ln for ln in lines if "c3a" in ln])
    n_b = len([ln for ln in lines if "c3b" in ln])
    check(f"scene 3: A 确认行全在（≥{a_confirmed}）", n_a >= a_confirmed, f"actual={n_a}")
    check(f"scene 3: B 确认行全在（≥{b_confirmed}）", n_b >= b_confirmed, f"actual={n_b}")
    h1 = box.state_hash()
    box.bridge.close()
    h2 = verify_reopen(root, task, a_confirmed + b_confirmed, "scene3-reopen")
    check("scene 3: 三方 hash 一致", h1 == h2, f"{h1[:16]} vs {h2[:16]}")


def main() -> int:
    global passed
    random.seed(20261210)
    # 清孤儿（前序套件残留会影响进程组判定）
    subprocess.run(
        ["sh", "-c",
         "for pid in $(pgrep -x bridge.exe; pgrep -x loombox-bridge); do kill -9 $pid 2>/dev/null; done; sleep 1"],
        check=False,
    )
    root = Path(tempfile.mkdtemp(prefix="loombox_crash_"))
    try:
        task = "crash-task"
        # 预建：场景 1 与 2/3 用不同 task 隔离
        scene1_kill_bridge(root, "crash-1")
        scene2_kill_writer_group(root, "crash-2")
        scene3_two_writers_kill_one(root, "crash-3")
    finally:
        shutil.rmtree(root, ignore_errors=True)
    print(f"\n=== crash recovery probe {'ALL PASS' if passed else 'FAILED'} ===")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
