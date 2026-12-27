#!/usr/bin/env python3
"""K6 确定性 golden 回归：固定事件序列 → 捕获可观测产物 → 逐字节比对 golden。

为后续所有性能/语义改动兜底——任何改变 stateHash / 导出 bundle / timeline /
audit 的无意行为都会让 golden diff 暴露。

产物（规范化、确定性排序后渲染）：
  - state_hash
  - export_events_jsonl（全量事件 JSONL，rewrite 后）
  - timeline（list[dict]，按 position 排序）
  - audit（文本）

运行：
    python3 scripts/k6_golden_test.py            # 比对 golden
    python3 scripts/k6_golden_test.py --update  # 刷新 golden（仅在确认行为
                                                 # 有意变更时使用）
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))
os.environ.setdefault("LOOMBOX_BRIDGE_PERSISTENT", "0")

from loomdb import LoomBox  # noqa: E402

GOLDEN_DIR = REPO / "tests" / "golden"
CASE = "k6-golden"


def build_box(root: Path) -> LoomBox:
    """固定种子事件序列——任何执行次序/时钟漂移不影响确定性。"""
    box = LoomBox.create(CASE, agent="agent:planner", root=root)
    ops = [
        {"op": "put_fact", "subject": "repo", "predicate": "buildTool", "object": "moonbit"},
        {"op": "put_fact", "subject": "repo", "predicate": "lang", "object": "moonbit"},
        {"op": "put_fact", "subject": "repo", "predicate": "license", "object": "Apache-2.0"},
        {"op": "set_task", "taskId": CASE, "field": "status", "value": "wip"},
        {"op": "set_task", "taskId": CASE, "field": "priority", "value": "high"},
        {"op": "add_observation", "tool": "p0", "status": "pass", "summary": "冷启动 < 100ms"},
        {"op": "add_observation", "tool": "p0", "status": "pass", "summary": "写路径 O(增量)"},
        {"op": "add_decision", "question": "脱敏是否进 stateHash", "choice": "旁路", "rationale": "逐字节一致"},
        {"op": "add_artifact", "name": "golden.txt", "uri": "local://k6", "contentHash": "00"},
        {"op": "set_policy", "key": "retention", "value": "permanent", "enabled": True},
    ]
    box._apply(ops)
    return box


def render(root: Path) -> dict[str, str]:
    """捕获并规范化各产物，返回 {产物名: 规范化文本}。"""
    box = build_box(root)
    timeline = sorted(box.timeline(), key=lambda e: e.get("position", 0))
    rendered = {
        "state_hash": box.state_hash() + "\n",
        "events_jsonl": box.export_events_jsonl() + ("" if box.export_events_jsonl().endswith("\n") else "\n"),
        "timeline": json.dumps(timeline, ensure_ascii=False, sort_keys=True, indent=2) + "\n",
        "audit": box.audit() + ("" if box.audit().endswith("\n") else "\n"),
    }
    return rendered


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--update", action="store_true", help="刷新 golden 文件")
    args = parser.parse_args()
    GOLDEN_DIR.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as tmp:
        rendered = render(Path(tmp))

    if args.update:
        for name, content in rendered.items():
            (GOLDEN_DIR / f"{name}.expected").write_text(content, encoding="utf-8")
        print(f"✅ golden 已刷新：{GOLDEN_DIR}")
        return 0

    # 比对模式
    failures = []
    for name, content in rendered.items():
        path = GOLDEN_DIR / f"{name}.expected"
        if not path.exists():
            failures.append(f"{name}: golden 不存在（用 --update 生成）")
            continue
        expected = path.read_text(encoding="utf-8")
        if content != expected:
            failures.append(f"{name}: 与 golden 不一致")
    if failures:
        print("❌ K6 golden 回归失败：")
        for f in failures:
            print(f"  - {f}")
        return 1
    print(f"✅ K6 golden 回归通过（{len(rendered)} 产物逐字节一致）")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
