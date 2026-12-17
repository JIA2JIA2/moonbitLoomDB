#!/usr/bin/env python3
"""zh28：P1 10k 序列全信息探针（每片 data 形态、时钟、降级、最终 hash）。"""
import sys, os, tempfile, pathlib

REPO = str(pathlib.Path(__file__).resolve().parents[1])
sys.path.insert(0, REPO + "/platform/sdk/python")
os.environ["LOOMBOX_BRIDGE"] = REPO + "/_build/native/release/build/cmd/bridge/bridge.exe"
os.environ["LOOMBOX_BRIDGE_PERSISTENT"] = "1"
from loomdb import LoomBox  # noqa: E402

tmp = tempfile.mkdtemp()
box = LoomBox.create("zh28", agent="agent:planner", root=tmp)
print(f"探针 env PERSISTENT={os.environ.get('LOOMBOX_BRIDGE_PERSISTENT')!r} Bridge._use_persistent={box.bridge._use_persistent}")
orig = box.bridge.call
trace = []
degraded_at = None

def spy(payload):
    op = payload.get("op")
    data = payload.get("data", "")
    if isinstance(data, str) and len(data) > 100:
        lines = data.split("\n")
        first_json = next((i for i, l in enumerate(lines) if l.startswith("{")), -1)
        trace.append((op, len(data), len(lines), lines[2][:14], first_json))
    try:
        return orig(payload)
    except Exception as exc:
        trace.append((op, "EXC", type(exc).__name__, repr(exc)[:80]))
        raise

box.bridge.call = spy
for i in range(0, 10000, 500):
    try:
        box._apply(
            [{"op": "put_fact", "subject": f"s{i // 50}", "predicate": f"p{i % 20}", "object": f"v{i + j}"} for j in range(500)]
        )
    except Exception as exc:
        degraded_at = i // 500 + 1
        print(f"片 {i // 500 + 1} 崩: {repr(exc)[:100]}")
        break

print(f"降级片: {degraded_at} usePersistent: {box.bridge._use_persistent}")
print(f"data 形态计数: {len(trace)} 次，clock 头分布:", sorted({t[3] for t in trace if len(t) > 3})[:5])
h = box.state_hash()
print(f"最终 state_hash: {h[:24]}（全零={h.endswith('0' * 8)}）")
d = box._data()
print(f"最终 _data(): {len(d)}B head={d[:12]!r} jsonl行={sum(1 for l in d.splitlines() if l.startswith('{'))}")
