#!/usr/bin/env python3
"""Smoke test for the platform CLI, native bridge, and Python SDK."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
CLI = REPO / "platform" / "cli" / "loombox.py"
SDK = REPO / "platform" / "sdk" / "python"
BRIDGE_BUILD = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"
BRIDGE_DIST = REPO / "dist" / "loombox-bridge"
# moon clean 只清 _build 不清 dist：半缺失时回退 dist 产物（同一构建输出）。
BRIDGE = BRIDGE_BUILD if BRIDGE_BUILD.exists() else BRIDGE_DIST


def run(
    root: Path, *args: str, expect: int = 0, input: str | None = None
) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    env["LOOMBOX_ROOT"] = str(root)
    env["LOOMBOX_BRIDGE"] = str(BRIDGE)
    proc = subprocess.run(
        [sys.executable, str(CLI), *args],
        capture_output=True,
        text=True,
        env=env,
        check=False,
        input=input,
    )
    if proc.returncode != expect:
        raise SystemExit(
            f"command {' '.join(args)} exited {proc.returncode}, wanted {expect}\n"
            f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    return proc


def main() -> int:
    if not BRIDGE.exists():
        raise SystemExit(
            "native bridge missing; run scripts/build_bridge.sh first"
        )
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        run(root, "create", "issue-42", "--agent", "agent:reviewer")
        run(root, "set", "issue-42", "status", "in_progress")
        run(root, "fact", "issue-42", "repo", "buildTool", "pnpm", "--source", "tool:scanner")
        run(root, "observe", "issue-42", "pnpm test", "fail", "3 failed")
        run(root, "set", "issue-42", "status", "blocked")
        context = json.loads(run(root, "context", "issue-42").stdout)
        assert context["status"] == "blocked", context
        assert context["facts"][0]["object"] == "pnpm", context
        assert context["observations"][0]["status"] == "fail", context
        why = json.loads(run(root, "why", "issue-42", "status").stdout)
        assert why["chain"], why
        actions = json.loads(run(root, "next", "issue-42").stdout)
        assert len(actions) == 1, actions
        events = run(root, "events", "issue-42").stdout
        assert "observationId" in events, events
        listed = run(root, "list").stdout
        assert "issue-42" in listed, listed
        run(root, "check", "issue-42")
        run(root, "fact", "issue-42", "repo", "buildTool", "npm", "--source", "tool:manual")
        failed = run(root, "check", "--all", expect=1)
        assert "contradictions=1" in failed.stdout, failed.stdout

        sys.path.insert(0, str(SDK))
        from loomdb import LoomBox

        box = LoomBox.open("issue-42", root=root)
        assert box.context()["status"] == "blocked"
        assert box.check()["contradictions"] == 1

        # ── batch：一次进程顺序执行多条子命令 ──
        # set done 之前先以同工具（pnpm test）复测成功解决未解决失败观测
        # （完成保护：未解决失败存在时显式 done 保持 blocked）。
        script = "\n".join(
            [
                "# comment line",
                "",
                'observe issue-42 "pnpm test" pass "3 fixed after patch"',
                "set issue-42 status done",
                "fact issue-42 repo ci green --source tool:ci",
                "--json why issue-42 status",
            ]
        )
        batched = run(root, "batch", "-", input=script)
        batch_lines = batched.stdout.splitlines()
        assert batch_lines[0].startswith("ok "), batched.stdout
        assert batch_lines[1].startswith("ok "), batched.stdout
        assert '"chain"' in batched.stdout, batched.stdout
        after = json.loads(run(root, "context", "issue-42").stdout)
        assert after["status"] == "done", after
        assert after["facts"][0]["object"] == "green", after

        # fail-fast：首条失败即停，后续行不再执行
        stopped = run(
            root,
            "--json",
            "batch",
            "-",
            expect=1,
            input="set missing-task status x\nset issue-42 status never\n",
        )
        rows = [json.loads(line) for line in stopped.stdout.splitlines()]
        assert len(rows) == 1 and not rows[0]["ok"], rows
        assert rows[0]["code"] == "E_TASK_NOT_FOUND", rows
        assert json.loads(run(root, "context", "issue-42").stdout)["status"] == "done"

        # --keep-going：全部执行，语法错误行也被逐行报告
        keep = run(
            root,
            "--json",
            "batch",
            "-",
            "--keep-going",
            expect=1,
            input="set issue-42 status ok3\nbad-command-no\ncontext issue-42\n",
        )
        rows = [json.loads(line) for line in keep.stdout.splitlines()]
        assert [row["ok"] for row in rows] == [True, False, True], rows
        set_result = json.loads(rows[0]["output"])
        assert set_result["ok"] is True and "stateHash" in set_result, rows[0]
        assert rows[1]["code"] == "E_INVALID_ARGUMENT", rows[1]
        assert json.loads(rows[2]["output"])["status"] == "ok3", rows[2]
        assert json.loads(run(root, "context", "issue-42").stdout)["status"] == "ok3"

        print("platform smoke: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())