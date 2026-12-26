#!/usr/bin/env python3
"""F5 传输压缩测试：响应 gzip（zlib+base64，GZ: 前缀）端到端验证。

设计
----
真实 bridge 端到端（wasm MVP 产物 + moonrun wrapper，D5/F3/F4 同款路径）。
产物/运行时缺失时 skip。内核侧只实现压缩（deflate 固定哈夫曼，纯
MoonBit），解压由宿主 zlib 承担（独立参照——内核 wbtest 与压缩器同源，
本探针的反解+内容比对是压缩正确性的决定性锚）。

plan.md F5 验收：传输字节数下降；旧客户端自动降级（保持现有兼容策略）。

覆盖
----
1. 字节下降：同一大盒 export（op=events）——enc=gzip 请求响应行字节
   显著小于不带的（阈值 30%）
2. 内容一致：解压后 events 与明文响应逐字节相同 + 压缩响应带 enc 标记
3. 小响应不压：单事件盒 enc 请求响应无 GZ: 前缀（worth 阈值内回退原文）
4. 旧客户端降级：不带 enc 的请求响应无 enc 字段、无 GZ: 前缀、内容正确
5. SDK 端到端：enc 全链路（SDK 声明 → bridge 压缩 → SDK 解压）下
   fact 写入 + events 读回完整、stateHash 与明文路径一致

实现注记（实测教训）：raw bridge 进程 BoxCache 为空，op=events 须带
data 段（盘面 events 全量，"@@stdin" + __END__ 协议）否则 bridge 用
空盒 create_box 应答（P2 语义）——events 字段为空导致对比失真；
>40KB body 单次 write 会被 moonbit async stdio 静默吞掉（P1 教训），
16KB 分块写对齐 SDK 惯例；readline 是阻塞调用，超时兜底须用读线程
（进程活但无响应时 poll() 恒 None、deadline 永不检查）。

运行
----
    python3 scripts/f5_transfer_test.py
    python3 -m pytest scripts/f5_transfer_test.py -v
"""

from __future__ import annotations

import base64
import json
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "platform" / "sdk" / "python"))

from loomdb import Bridge, FileStore, LoomBox  # noqa: E402

MOONRUN_CANDIDATES = [
    shutil.which("moonrun"),
    Path.home() / ".moon" / "bin" / "moonrun",
]
WASM_CANDIDATES = [
    REPO / "_build/wasm/release/build/cmd/bridge/bridge.wasm",
    REPO / "dist/loombox-bridge.wasm",
]

# 压缩白名单（对齐 bridge compress_response_fields / SDK _GZ_FIELDS）
GZ_FIELDS = ("events", "appendedEvents", "snapshot", "audit")
GZ_PREFIX = "GZ:"


def _make_wrapper(tmp: Path) -> Path | None:
    moonrun = next((c for c in MOONRUN_CANDIDATES if c and Path(c).exists()), None)
    wasm = next((c for c in WASM_CANDIDATES if c.exists()), None)
    if moonrun is None or wasm is None:
        return None
    wrapper = tmp / "loombox-bridge-wrapper.sh"
    wrapper.parent.mkdir(parents=True, exist_ok=True)
    wrapper.write_text(
        "#!/bin/sh\nexec '%s' '%s' \"$@\"\n" % (Path(moonrun).resolve(), wasm.resolve()),
        encoding="utf-8",
    )
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IEXEC)
    return wrapper


def _spawn(wrapper: Path, cwd: Path) -> subprocess.Popen:
    return subprocess.Popen(
        [str(wrapper)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        text=True,
        cwd=str(cwd),
    )


def _roundtrip(
    proc: subprocess.Popen, payload: dict, seg: str | None = None,
    timeout: float = 30.0,
) -> tuple[int, dict]:
    """发一行请求（seg 非 None 时追加 stdin 段），返回 (响应行字节, dict)。

    段协议：request 行 + seg + "__END__" 行（bridge read_events_from_stdin
    逐行读到 __END__ 为止）。body 16KB 分块写（P1 静默吞写教训），
    响应用读线程 + join(timeout)（readline 阻塞调用无法内联超时）。"""
    assert proc.stdin is not None and proc.stdout is not None
    body = json.dumps(payload, separators=(",", ":")) + "\n"
    if seg is not None:
        body += seg + "\n__END__\n"
    for offset in range(0, len(body), 16384):
        proc.stdin.write(body[offset:offset + 16384])
    proc.stdin.flush()
    result: list[str] = []

    def _reader() -> None:
        result.append(proc.stdout.readline())

    reader = threading.Thread(target=_reader, daemon=True)
    reader.start()
    reader.join(timeout=timeout)
    if not result or not result[0]:
        raise RuntimeError("bridge 无响应（进程死/超时/挂死）")
    resp = result[0]
    return len(resp.encode("utf-8")), json.loads(resp)


def _ungz(resp: dict, field: str) -> str:
    """GZ: 前缀字段还原（独立实现，不借 SDK——压缩正确性的独立参照）。"""
    value = resp.get(field)
    if isinstance(value, str) and value.startswith(GZ_PREFIX):
        import zlib

        return zlib.decompress(base64.b64decode(value[len(GZ_PREFIX):])).decode("utf-8")
    return value if isinstance(value, str) else ""


def main() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="f5-transfer-"))
    wrapper = _make_wrapper(tmp)
    if wrapper is None:
        print("SKIP: moonrun/wasm 产物缺失（F5 验证路径不可用）")
        shutil.rmtree(tmp, ignore_errors=True)
        return 0

    checks: list[tuple[str, bool]] = []
    try:
        # ── 造大盒：SDK 端到端写 200 事件（LoomBox 全链路已带 enc 声明）─
        bridge = Bridge(path=wrapper)
        box = LoomBox.create("f5-big", agent="agent:a", root=tmp, bridge=bridge)
        for i in range(200):
            box.fact(f"s{i}", "p", f"value-{i}-{'x' * 20}")
        bridge.close()  # SDK 阶段收官——raw 探针前释放（消除并发进程变量）

        seg = FileStore(root=tmp).events("f5-big")
        proc = _spawn(wrapper, tmp)

        # ── 场景 1+2：raw bridge 双请求对比（enc on/off）─────────────
        base_payload = {"op": "events", "taskId": "f5-big", "agentId": "agent:a",
                        "data": "@@stdin"}
        plain_bytes, plain_resp = _roundtrip(proc, dict(base_payload), seg=seg)
        gz_bytes, gz_resp = _roundtrip(proc, dict(base_payload, enc="gzip"), seg=seg)
        plain_events = plain_resp.get("events", "")
        gz_events = _ungz(gz_resp, "events")
        checks.append(("场景1 传输字节下降 ≥30%",
                       gz_bytes < plain_bytes * 0.7))
        checks.append(("场景2 解压内容与明文响应逐字节一致",
                       gz_events == plain_events and plain_events != ""))
        checks.append(("场景2 压缩响应带 enc:gzip 标记与 GZ: 前缀",
                       gz_resp.get("enc") == "gzip"
                       and gz_resp.get("events", "").startswith(GZ_PREFIX)))

        # ── 场景 3：小响应不压（worth 阈值）────────────────────────
        small_bridge = Bridge(path=wrapper)
        small = LoomBox.create("f5-small", agent="agent:a", root=tmp,
                               bridge=small_bridge)
        small.fact("s", "p", "v")
        small_bridge.close()
        small_seg = FileStore(root=tmp).events("f5-small")
        proc2 = _spawn(wrapper, tmp)
        _, small_resp = _roundtrip(
            proc2, dict(base_payload, taskId="f5-small", enc="gzip"), seg=small_seg)
        small_events = small_resp.get("events", "")
        checks.append(("场景3 小响应不压（worth 阈值内回退原文）",
                       small_events != "" and not small_events.startswith(GZ_PREFIX)))

        # ── 场景 4：旧客户端降级（无 enc → 原文响应）────────────────
        checks.append(("场景4 旧客户端降级：响应无 enc 字段且无 GZ: 前缀",
                       "enc" not in plain_resp
                       and not plain_events.startswith(GZ_PREFIX)
                       and plain_events != ""))

        # ── 场景 5：SDK 全链路状态一致（enc 路径写入读回）───────────
        sdk_bridge = Bridge(path=wrapper)
        sdk_box = LoomBox.open("f5-big", agent="agent:a", root=tmp, bridge=sdk_bridge)
        sdk_box.fact("post-gz", "p", "written-through-compressed-path")
        ids = {json.loads(line).get("subject")
               for line in sdk_box.events().splitlines() if line.startswith("{")}
        checks.append(("场景5 SDK enc 全链路：写入读回完整",
                       {f"s{i}" for i in range(200)} | {"post-gz"} <= ids))

        # stateHash 对比：enc 与 plain 路径一致
        _, hash_plain = _roundtrip(
            proc, {"op": "state_hash", "taskId": "f5-big", "agentId": "agent:a",
                   "data": "@@stdin"}, seg=seg)
        _, hash_gz = _roundtrip(
            proc, {"op": "state_hash", "taskId": "f5-big", "agentId": "agent:a",
                   "data": "@@stdin", "enc": "gzip"}, seg=seg)
        checks.append(("场景5 stateHash 两路径一致",
                       hash_plain.get("stateHash") == hash_gz.get("stateHash")))

        for p in (proc, proc2):
            p.stdin.write("exit\n")
            p.stdin.flush()
            p.stdin.close()

        print(f"  传输字节: plain={plain_bytes} gzip={gz_bytes} "
              f"(降至 {gz_bytes * 100 // max(plain_bytes, 1)}%)")
        for name, ok in checks:
            print(f"  {'✅' if ok else '❌'} {name}")
        failed = [name for name, ok in checks if not ok]
        if failed:
            print(f"\nF5 验收结果：FAILED（{len(failed)} 项未达）")
            return 1
        print("\nF5 验收结果：ALL PASS")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
