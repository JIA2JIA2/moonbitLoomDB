#!/usr/bin/env python3
"""J7：CI 检查增强——完整性校验 / 悬空引用 / 加密状态检查。

扫描指定目录下所有盒数据（box.json + events.jsonl），执行三项检查：
  1. 完整性：JSONL 每行合法、事件 id 唯一、clock 单调非减
  2. 悬空引用：DecisionAdded 的 supports/against 引用的 fact/observation id 都存在
  3. 加密状态：box.json encryption 字段与实际文件内容一致

用法：python3 ci_checks.py <data-dir> [--verbose]
退出码：0=全通过，1=有检查失败
"""

import json
import sys
import os
import glob
from pathlib import Path


class CheckResult:
    def __init__(self):
        self.errors = []
        self.warnings = []

    def error(self, msg):
        self.errors.append(msg)

    def warn(self, msg):
        self.warnings.append(msg)

    @property
    def ok(self):
        return len(self.errors) == 0


def check_integrity(box_dir, result):
    """检查 1：events.jsonl 完整性"""
    events_path = box_dir / "events.jsonl"
    if not events_path.exists():
        return

    seen_ids = set()
    prev_clock = -1
    line_num = 0

    with open(events_path, "r") as f:
        for line in f:
            line_num += 1
            line = line.strip()
            if not line:
                continue
            try:
                evt = json.loads(line)
            except json.JSONDecodeError as e:
                result.error(f"{box_dir.name}/events.jsonl:{line_num}: JSON 解析失败: {e}")
                continue

            eid = evt.get("id", "")
            if not eid:
                result.error(f"{box_dir.name}/events.jsonl:{line_num}: 缺少 id 字段")
                continue
            if eid in seen_ids:
                result.error(f"{box_dir.name}/events.jsonl:{line_num}: 重复 id: {eid}")
            seen_ids.add(eid)

            clock = evt.get("clock", evt.get("lamport", 0))
            if clock < prev_clock:
                result.warn(
                    f"{box_dir.name}/events.jsonl:{line_num}: clock 非单调 "
                    f"({prev_clock} → {clock})"
                )
            prev_clock = clock


def check_dangling_refs(box_dir, result):
    """检查 2：decision 的 supports/against 引用是否悬空"""
    events_path = box_dir / "events.jsonl"
    if not events_path.exists():
        return

    fact_ids = set()
    observation_ids = set()
    decision_refs = []  # (line_num, decision_id, refs_list, direction)

    with open(events_path, "r") as f:
        for line_num, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                evt = json.loads(line)
            except json.JSONDecodeError:
                continue

            evt_type = evt.get("type", "")
            eid = evt.get("id", "")

            if evt_type == "FactAdded":
                fact_ids.add(eid)
            elif evt_type == "ObservationAdded":
                observation_ids.add(eid)
            elif evt_type == "DecisionAdded":
                supports = evt.get("supports", [])
                against = evt.get("against", [])
                if supports:
                    decision_refs.append((line_num, eid, supports, "supports"))
                if against:
                    decision_refs.append((line_num, eid, against, "against"))

    known_ids = fact_ids | observation_ids

    for line_num, decision_id, refs, direction in decision_refs:
        for ref in refs:
            if ref not in known_ids:
                result.error(
                    f"{box_dir.name}/events.jsonl:{line_num}: Decision {decision_id} "
                    f"{direction} 引用悬空: {ref}"
                )


def check_encryption_state(box_dir, result):
    """检查 3：box.json encryption 字段一致性"""
    meta_path = box_dir / "box.json"
    if not meta_path.exists():
        return

    try:
        with open(meta_path, "r") as f:
            meta = json.load(f)
    except json.JSONDecodeError as e:
        result.error(f"{box_dir.name}/box.json: JSON 解析失败: {e}")
        return

    has_enc_meta = "encryption" in meta
    events_path = box_dir / "events.jsonl"

    if events_path.exists():
        with open(events_path, "r") as f:
            first_line = f.readline().strip()
        if first_line:
            try:
                first_evt = json.loads(first_line)
                # 加密事件行的 type 不会是标准类型（密文）
                evt_type = first_evt.get("type", "")
                is_encrypted_content = evt_type not in (
                    "FactAdded", "ObservationAdded", "DecisionAdded",
                    "ArtifactAdded", "FactRetracted", "ObservationRetracted",
                    "ArtifactRetracted", "DecisionRetracted",
                    "TaskSet", "TaskCleared",
                )
                if has_enc_meta and not is_encrypted_content:
                    result.warn(
                        f"{box_dir.name}: box.json 标记加密但 events.jsonl 是明文"
                    )
                elif not has_enc_meta and is_encrypted_content:
                    result.warn(
                        f"{box_dir.name}: box.json 无 encryption 元数据但 events.jsonl 疑似加密"
                    )
            except json.JSONDecodeError:
                # 密文不是合法 JSON——如果没有 enc 元数据就是问题
                if not has_enc_meta:
                    result.error(
                        f"{box_dir.name}: events.jsonl 首行非 JSON 但 box.json 无 encryption 元数据"
                    )


def main():
    if len(sys.argv) < 2:
        print("用法: python3 ci_checks.py <data-dir> [--verbose]", file=sys.stderr)
        sys.exit(1)

    data_dir = Path(sys.argv[1])
    verbose = "--verbose" in sys.argv

    if not data_dir.is_dir():
        print(f"错误: {data_dir} 不是目录", file=sys.stderr)
        sys.exit(1)

    result = CheckResult()

    # 扫描所有含 box.json 的子目录
    box_dirs = sorted(
        parent for parent in data_dir.rglob("box.json")
    )
    if not box_dirs:
        print(f"未找到盒数据（{data_dir} 下无 box.json）")
        sys.exit(0)

    for box_meta in box_dirs:
        box_dir = box_meta.parent
        check_integrity(box_dir, result)
        check_dangling_refs(box_dir, result)
        check_encryption_state(box_dir, result)

    box_count = len(box_dirs)

    if result.warnings and verbose:
        for w in result.warnings:
            print(f"  WARN: {w}")

    if result.errors:
        print(f"J7 CI 检查失败（{box_count} 个盒，{len(result.errors)} 个错误）:")
        for e in result.errors:
            print(f"  ERROR: {e}")
        sys.exit(1)
    else:
        warn_count = len(result.warnings)
        print(f"J7 CI 检查通过（{box_count} 个盒，0 错误，{warn_count} 警告）")
        sys.exit(0)


if __name__ == "__main__":
    main()
