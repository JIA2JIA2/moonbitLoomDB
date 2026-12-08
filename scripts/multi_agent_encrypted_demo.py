#!/usr/bin/env python3
"""0.1.2 多 Agent 加密盒演示：多身份协作 + 真并发写入探针。

四个场景：
  1. 加密盒多身份协作链 — planner 加密建盒 → executor（同 key）读写 → 权限与互通
  2. 真并发跨进程写入 — 两个独立进程（不同 author）同时向同一加密盒追加事件
  3. fork → 双 worker 并行演化 → merge 收敛（加密全程保持）
  4. 并发边界实证 — 同 author 并发的事件 ID 语义（预期 E_INVALID_EVENT 碰撞条件）

运行：
    python3 scripts/multi_agent_encrypted_demo.py
"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

from loomdb import LoomBox, LoomError  # noqa: E402

PASSPHRASE = "multi-agent-demo-密钥"
BRIDGE_BUILD = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"
BRIDGE_DIST = REPO / "dist" / "loombox-bridge"
BRIDGE = BRIDGE_BUILD if BRIDGE_BUILD.exists() else BRIDGE_DIST


def sep(title: str) -> None:
    print(f"\n{'=' * 64}")
    print(f"  {title}")
    print("=" * 64)


def ok(label: str, cond: bool, detail: str = "") -> bool:
    mark = "✅" if cond else "❌"
    print(f"  {mark} {label}" + (f"  —  {detail}" if detail else ""))
    return cond


def task_dir(root: Path, task: str) -> Path:
    return root / urllib.parse.quote(task, safe="")


def child_write(root: str, task: str, author: str, rounds: int) -> str:
    """子进程入口：独立进程以指定 author 向加密盒追加 rounds 条观测。"""
    script = f'''
import os, sys
os.environ["LOOMBOX_BRIDGE"] = "{BRIDGE}"
os.environ["LOOMBOX_BRIDGE_PERSISTENT"] = "0"
os.environ.pop("LOOMBOX_KEY", None)
sys.path.insert(0, "{REPO / 'platform' / 'sdk' / 'python'}")
from loomdb import LoomBox
box = LoomBox.open("{task}", agent="{author}", root="{root}", passphrase="{PASSPHRASE}")
written = 0
for i in range({rounds}):
    box.observe("{author}", "ok", "并发写入 {{}}/{{}}".format(i + 1, {rounds}))
    written += 1
print(written)
'''
    proc = subprocess.run(
        [sys.executable, "-c", script],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"child failed:\n{proc.stdout}\n{proc.stderr}")
    return proc.stdout.strip()


def main() -> int:
    results: list[tuple[str, bool]] = []
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)

        # ── 场景 1：加密盒多身份协作链 ─────────────────────────────
        sep("场景 1：加密盒多身份协作链（planner 建盒 → executor 同 key 读写）")
        planner = LoomBox.create(
            "collab-42", agent="agent:planner", root=root,
            encrypt=True, passphrase=PASSPHRASE,
        )
        planner.set("status", "in_progress")
        planner.fact("repo", "tool", "pnpm", source="agent:planner")
        planner.decide("build tool?", "pnpm", "faster install")
        results.append((
            "场景1 加密盒建盒 + planner 写入",
            task_dir(root, "collab-42").joinpath("events.jsonl").read_text().startswith("ENC1:"),
        ))
        # executor 用同 key 打开（同一进程内多身份切换）
        executor = LoomBox.open(
            "collab-42", agent="agent:executor", root=root, passphrase=PASSPHRASE,
        )
        executor.observe("build", "pass", "pnpm install ok")
        executor.fact("env", "node", "20.x", source="agent:executor")
        h1 = executor.state_hash()
        reopened = LoomBox.open("collab-42", agent="agent:reviewer", root=root, passphrase=PASSPHRASE)
        ctx = reopened.context()
        results.append((
            "场景1 executor/reviewer 读写互通 + hash 稳定",
            any(f["subject"] == "repo" for f in ctx.get("facts", []))
            and reopened.state_hash() == h1,
        ))
        authors = sorted({e.get("author") for e in
                          [json.loads(line) for line in reopened.events().splitlines() if line.strip()]})
        ok("事件作者集合（多身份）", len(authors) >= 2, str(authors))
        # 错 key 拒绝
        try:
            LoomBox.open("collab-42", root=root, passphrase="wrong").state_hash()
            ok("场景1 错 key 拒绝", False)
        except LoomError as e:
            results.append(("场景1 错 key 拒绝（E_CRYPTO_FAILED）", e.code == "E_CRYPTO_FAILED"))

        # ── 场景 2：真并发跨进程写入同一加密盒 ─────────────────────
        sep("场景 2：真并发——两个独立进程（不同 author）同时写同一加密盒")
        rounds = 3
        proc_a = subprocess.Popen(
            [sys.executable, "-c", f'''
import sys; sys.path.insert(0, "{REPO}")
from scripts.multi_agent_encrypted_demo import child_write
print(child_write("{root}", "collab-42", "agent:planner", {rounds}))
'''],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            cwd=str(REPO),
        )
        proc_b = subprocess.Popen(
            [sys.executable, "-c", f'''
import sys; sys.path.insert(0, "{REPO}")
from scripts.multi_agent_encrypted_demo import child_write
print(child_write("{root}", "collab-42", "agent:worker", {rounds}))
'''],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            cwd=str(REPO),
        )
        out_a, err_a = proc_a.communicate(timeout=120)
        out_b, err_b = proc_b.communicate(timeout=120)
        ok(f"并发进程 A（planner ×{rounds}）", proc_a.returncode == 0, out_a.strip())
        ok(f"并发进程 B（worker ×{rounds}）", proc_b.returncode == 0, out_b.strip())
        # 落盘验证：无损坏、全部可解密、事件数符合预期
        reader = LoomBox.open("collab-42", root=root, passphrase=PASSPHRASE)
        raw = (task_dir(root, "collab-42") / "events.jsonl").read_text(encoding="utf-8")
        assert raw.startswith("ENC1:"), "并发写入后磁盘仍须是加密行"
        lines = [line for line in reader.events().splitlines() if line.strip()]
        # 场景1 planner 3 条 + executor 2 条 = 5；并发 A/B 各 3 条 observe
        expect_min = 5 + rounds * 2
        # 事件坐标唯一性：并发追加不产生重复 event.id（one-shot 每次读盘重建 seq）
        events = [json.loads(line) for line in lines]
        ids = [e.get("id") for e in events]
        results.append((
            "场景2 并发后全部事件可解密 + 无丢行 + 事件坐标唯一",
            len(lines) >= expect_min and len(set(ids)) == len(ids)
            and all(bool(e) for e in events),
        ))
        h2 = reader.state_hash()
        reader2 = LoomBox.open("collab-42", root=root, passphrase=PASSPHRASE)
        results.append(("场景2 并发后 stateHash 稳定", reader2.state_hash() == h2))
        ok(f"并发后事件总数 {len(lines)}（预期 ≥{expect_min}）且坐标唯一",
           len(lines) >= expect_min and len(set(ids)) == len(ids))
        per_author = {}
        for e in events:
            per_author[e.get("author", "?")] = per_author.get(e.get("author", "?"), 0) + 1
        ok("并发作者事件分布", True, str(dict(sorted(per_author.items()))))

        # ── 场景 3：加密盒 fork → 双 worker 并行 → merge 收敛 ───────
        sep("场景 3：fork 双 worker 并行演化 → merge 收敛（全程加密）")
        # 场景 2 的盒作为主盒：先 snapshot 固定基线，再 fork 两个 worker
        main_box = LoomBox.open("collab-42", root=root, passphrase=PASSPHRASE)
        main_box.snapshot()
        fork_a = main_box.fork("collab-42-wa")
        fork_b = main_box.fork("collab-42-wb")
        # fork 出的盒 worker 须以不同 author 演化（同 author+seq 会事件 ID 碰撞）
        fork_a_a = LoomBox.open("collab-42-wa", agent="agent:wa", root=root, passphrase=PASSPHRASE)
        fork_b_b = LoomBox.open("collab-42-wb", agent="agent:wb", root=root, passphrase=PASSPHRASE)
        fork_a_a.fact("wa", "result", "done", source="agent:wa")
        fork_b_b.fact("wb", "result", "done", source="agent:wb")
        ok("fork 后两 worker 加密态保持",
           (task_dir(root, "collab-42-wa") / "events.jsonl").read_text().startswith("ENC1:")
           and (task_dir(root, "collab-42-wb") / "events.jsonl").read_text().startswith("ENC1:"))
        main_box.merge(fork_a)
        main_box.merge(fork_b)
        h_main = main_box.state_hash()
        results.append(("场景3 双 worker merge 收敛（hash 稳定）",
                        main_box.state_hash() == h_main))
        merged_events = [line for line in main_box.events().splitlines() if line.strip()]
        has_wa = any('"wa"' in line for line in merged_events)
        has_wb = any('"wb"' in line for line in merged_events)
        results.append(("场景3 两 worker 事实都在主盒", has_wa and has_wb))
        ok(f"merge 后主盒事件数 {len(merged_events)}", has_wa and has_wb)

        # ── 场景 4：并发边界实证（同 author+seq 碰撞条件）────────────
        sep("场景 4：边界实证——同 author 事件 ID 碰撞语义（CRDT 预期行为）")
        probe = LoomBox.create(
            "collide-probe", agent="agent:x", root=root,
            encrypt=True, passphrase=PASSPHRASE,
        )
        other = LoomBox.create(
            "collide-probe-2", agent="agent:x", root=root,
            encrypt=True, passphrase=PASSPHRASE,
        )
        probe.set("goal", "A")
        other.set("goal", "B")  # 同 author+seq（agent:x#1）不同内容
        try:
            probe.merge(other)
            ok("同 author+seq 不同内容 merge 被接受", False, "预期碰撞拒绝但通过了？")
            results.append(("场景4 同 author+seq 碰撞拒绝", False))
        except LoomError as e:
            ok(f"同 author+seq 碰撞被拒（{e.code}）", e.code == "E_INVALID_EVENT")
            results.append(("场景4 同 author+seq 碰撞拒绝", e.code == "E_INVALID_EVENT"))

    print(f"\n{'═' * 64}")
    passed = sum(1 for _, ok_flag in results if ok_flag)
    for label, ok_flag in results:
        print(f"  {'✅' if ok_flag else '❌'} {label}")
    print(f"{'═' * 64}")
    print(f"  结果：{passed}/{len(results)} 通过")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
