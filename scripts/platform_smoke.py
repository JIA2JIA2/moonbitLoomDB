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
BRIDGE = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"


def run(root: Path, *args: str, expect: int = 0) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    env["LOOMBOX_ROOT"] = str(root)
    env["LOOMBOX_BRIDGE"] = str(BRIDGE)
    proc = subprocess.run(
        [sys.executable, str(CLI), *args],
        capture_output=True,
        text=True,
        env=env,
        check=False,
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
        print("platform smoke: ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())