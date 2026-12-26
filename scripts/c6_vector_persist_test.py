#!/usr/bin/env python3
"""C6 向量索引持久化测试：box.ivf 落盘 → 重开 load_ivf 免重建 → 检索命中。

moonrun + wasm MVP bridge 真实端到端（产物缺失时 skip）。
"""

import json
import os
import shutil
import stat
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

from loomdb import Bridge, LoomBox  # noqa: E402

MOONRUN = shutil.which("moonrun") or Path.home() / ".moon" / "bin" / "moonrun"
WASM = REPO / "_build/wasm/release/build/cmd/bridge/bridge.wasm"


def _wrapper_bridge(tmp: Path):
    if not (Path(MOONRUN).exists() and WASM.exists()):
        print("skip: moonrun/wasm bridge 产物缺失")
        return None
    wrapper = tmp / "loombox-bridge-wrapper.sh"
    wrapper.write_text(
        f"#!/bin/sh\nexec '{Path(MOONRUN).resolve()}' '{WASM.resolve()}' \"$@\"\n",
        encoding="utf-8",
    )
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IEXEC)
    return Bridge(path=wrapper)


def main() -> None:
    tmp = Path(tempfile.mkdtemp())
    bridge = _wrapper_bridge(tmp)
    if bridge is None:
        return
    # 写入 6 向量（box.ivf 落盘）
    box = LoomBox.create("c6-e2e", agent="agent:src", root=tmp, bridge=bridge)
    for i in range(6):
        vec = [1.0, 0.0, float(i) / 10] if i < 3 else [0.0, 1.0, float(i) / 10]
        box.set_vector(f"emb{i}", vec)
    ivf_path = box.store.ivf_path("c6-e2e")
    assert ivf_path.exists(), "set_vector 后 box.ivf 应落盘"
    head = ivf_path.read_text(encoding="utf-8").splitlines()[0]
    assert head.startswith("LOOMIVF1|"), head

    # 重新 open：load_ivf 锚匹配 → 免重建，检索可用
    reopened = LoomBox.open("c6-e2e", agent="agent:src", root=tmp, bridge=bridge)
    hits = reopened.search_vectors([1.0, 0.0, 0.1], limit=2)
    assert len(hits) == 2, f"expected 2 hits, got {len(hits)}"
    assert hits[0]["id"].startswith("emb"), hits[0]

    # 向量集变化 → 锚变 → set_vector 落盘新索引；旧 box.ivf 不再匹配（内核防线）
    reopened.set_vector("emb-new", [0.5, 0.5, 0.0])
    new_head = ivf_path.read_text(encoding="utf-8").splitlines()[0]
    assert new_head != head, "向量集变化后锚应更新"
    hits2 = reopened.search_vectors([1.0, 0.0, 0.1], limit=3)
    assert len(hits2) == 3
    bridge.close()
    shutil.rmtree(tmp, ignore_errors=True)
    print("C6 vector persist test: ALL PASS (dump/load/anchor-update/search)")


if __name__ == "__main__":
    main()
