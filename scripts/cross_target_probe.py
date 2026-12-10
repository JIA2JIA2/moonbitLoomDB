#!/usr/bin/env python3
"""跨 target 差分测试：同一输入在 native / wasm(MVP) 下 stateHash 与导出字节一致。

形态：进程级差分——同一请求（含 ops / data 段 / merge otherData 段）分别喂
native bridge（dist/loombox-bridge）与 wasm bridge（dist/loombox-bridge.wasm
经 moonrun），逐字节比对响应（sha256 摘要）。响应包含 stateHash /
appendedEvents / snapshot / events JSONL / context / timeline——导出字节全部
内含。同一 MoonBit 内核代码经不同编译 target 应产生逐字节一致的序列化输出
——差分的就是编译 target 不改变语义。

输入集覆盖跨 target 高发区：ASCII、Unicode（中文/emoji/组合字符/零宽）、
转义与控制字符、10KB 长串、多事件类型（fact/observation/decision/artifact/
policy）、retract、merge（otherData 段）、幂等重放。

js target：moonbitlang core async 的 @stdio.stdin 在 js 后端是 polyfill 立即
失败（"not supported on wasm-gc/js backend"，polyfill.mbt:32）——js bridge
无 stdin/argv 输入通道（实测 E_INVALID_JSON），进程级差分不可达。js 侧由
内核级差分覆盖：loomdb/cross_target_wbtest.mbt 期望值锚（native 标定）经
`moon test --target js` 同断言验证（wasm 同理 --target wasm）——三端同锚。

先决：moon build cmd/bridge --target native --release + sh scripts/build_wasm.sh
（moonrun 存在性缺失时 wasm 段 SKIP 并注明）。
"""
from __future__ import annotations

import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
NATIVE = [str(REPO / "dist" / "loombox-bridge")]
# moonrun 可能不在调用方 PATH（聚合链 export ~/.moon/bin，直调 shell 未必）——
# which 失败时回退常见安装位置
MOONRUN = shutil.which("moonrun") or str(Path.home() / ".moon" / "bin" / "moonrun")
WASM = [MOONRUN, str(REPO / "dist" / "loombox-bridge.wasm")]

passed = True


def check(name: str, cond: bool, detail: str = "") -> bool:
    global passed
    if not cond:
        passed = False
    print(f"  [{'ok' if cond else 'FAIL'}] {name}" + (f" — {detail}" if detail else ""))
    return cond


def sha(s: str) -> str:
    return hashlib.sha256(s.encode("utf-8")).hexdigest()[:16]


def one_req(cmd: list[str], req: dict, segs: list[str] | None = None, timeout: float = 60) -> str:
    """单请求进程交互：request 行 + 数据段（每段 __END__ 结尾）+ exit 行。"""
    body = json.dumps(req, separators=(",", ":")) + "\n"
    for seg in segs or []:
        body += seg + "\n__END__\n"
    body += "exit\n"  # 主循环特判裸 "exit" 字面量优雅退出（{"op":"exit"} 无此 op 分支会挂）
    p = subprocess.run(cmd, input=body.encode("utf-8"), capture_output=True, timeout=timeout)
    out = p.stdout.decode("utf-8")
    lines = [line for line in out.splitlines() if line.strip()]
    if not lines:
        raise RuntimeError(f"no response rc={p.returncode} stderr={p.stderr.decode()[:150]}")
    return lines[0]


def diff_field(native_resp: str, wasm_resp: str) -> str:
    """首个不一致字段定位（差分诊断；一致时返回 identical）。"""
    if native_resp == wasm_resp:
        return "<identical>"
    try:
        n = json.loads(native_resp)
        w = json.loads(wasm_resp)
        for k in sorted(set(n) | set(w)):
            if n.get(k) != w.get(k):
                return f"field={k}"
        return "<all-fields-equal-but-bytes-differ>"
    except Exception:  # noqa: BLE001
        return "<unparseable>"


def fact_op(s: str, p: str, o: str) -> dict[str, str]:
    return {"op": "put_fact", "subject": s, "predicate": p, "object": o, "source": "agent:x"}


# ops 差分输入集（跨 target 高发区）
OP_SETS: dict[str, list[dict]] = {
    "ascii": [fact_op("repo", f"k{i:03d}", f"v{i}") for i in range(1, 6)],
    "unicode": [
        fact_op("repo", "中文键✓", "emoji🚀值"),
        fact_op("repo", "combinaISON é́", "z​ero-width"),  # 组合字符 + 零宽空格
        fact_op("repo", "tab\tkey", "nl\nvalue"),  # 制表与换行
    ],
    "escape": [
        fact_op('q"uote', "back\\slash", 'mix"\\end'),
        fact_op("ctrl\x01char", "del\x7f", "bell\x07"),
    ],
    "long": [fact_op("repo", "long10k", "x" * 10_000)],
    "types": [
        {"op": "add_observation", "tool": "lint", "status": "pass", "summary": "检查通过 ✓", "outputRef": "file://out.txt"},
        {"op": "add_decision", "question": "选 A 还是 B？", "choice": "A", "rationale": "更快", "dependsOn": ["dep1", "dep2"]},
        {"op": "add_artifact", "name": "artifact 🎯", "uri": "file://a.bin", "contentHash": "sha256:abc"},
        {"op": "set_task", "field": "status", "value": "in-progress"},
        {"op": "set_policy", "key": "merge", "value": "manual", "enabled": True},
    ],
    "retract": [fact_op("repo", "rk", "v"), {"op": "retract_fact", "subject": "repo", "predicate": "rk"}],
}


def apply_req(task: str, ops: list[dict]) -> dict:
    return {
        "op": "apply",
        "taskId": task,
        "agentId": "agent:x",
        "protocolVersion": 4,
        "lastSnapshotClock": 0,
        "omitStateHash": False,
        "ops": ops,
    }


def data_req(op: str, task: str, **extra) -> dict:
    req = {"op": op, "taskId": task, "agentId": "agent:x", "data": "@@stdin"}
    req.update(extra)
    return req


def main() -> int:
    global passed
    sys.stdout.reconfigure(line_buffering=True)  # 后台/管道下也能看到进度
    if not (REPO / "dist" / "loombox-bridge").exists():
        print("native bridge missing — run scripts/build_bridge.sh first", file=sys.stderr)
        return 2

    import shutil

    if not (Path(MOONRUN).exists() and (REPO / "dist" / "loombox-bridge.wasm").exists()):
        print("moonrun / wasm bridge missing — run scripts/build_wasm.sh (probe needs both targets)")
        return 2

    print("\n=== cross-target differential (native vs wasm/MVP, byte-exact) ===")

    # ── S1: ops 级差分（apply 响应整字节：stateHash+appendedEvents+snapshot）──
    events_by_set: dict[str, str] = {}
    print("\n--- S1: ops-level apply (response bytes) ---")
    for name, ops in OP_SETS.items():
        task = f"diff-{name}"
        req = apply_req(task, ops)
        try:
            n = one_req(NATIVE, req)
            w = one_req(WASM, req)
        except RuntimeError as e:
            check(f"ops[{name}] 双端响应可得", False, str(e)[:100])
            continue
        check(f"ops[{name}] 响应逐字节一致 ({sha(n)})", sha(n) == sha(w), diff_field(n, w))
        try:
            events_by_set[name] = json.loads(n)["appendedEvents"].strip()
        except KeyError:
            check(f"ops[{name}] appendedEvents 字段存在", False, n[:120])

    # ── S2: data 级差分（同 E 导入后 events / state_hash / context / timeline）──
    print("\n--- S2: data-level ops on identical event sets ---")
    for name, ev in events_by_set.items():
        task = f"diff-{name}"
        for op in ("events", "state_hash", "context", "timeline"):
            try:
                n = one_req(NATIVE, data_req(op, task), [ev])
                w = one_req(WASM, data_req(op, task), [ev])
                check(f"data[{name}] {op} 字节一致", sha(n) == sha(w), diff_field(n, w))
            except RuntimeError as e:
                check(f"data[{name}] {op}", False, str(e)[:100])

    # ── S3: merge 级差分（data + otherData 双段）──
    print("\n--- S3: merge (data + otherData segments) ---")
    ev_a = events_by_set.get("unicode", "")
    ev_b = events_by_set.get("types", "")
    if ev_a and ev_b:
        req_m = {
            "op": "merge",
            "taskId": "merge-a",
            "agentId": "agent:x",
            "data": "@@stdin",
            "otherData": "@@stdin",
            "otherTaskId": "merge-b",
            "lastSnapshotClock": 0,
            "omitStateHash": False,
        }
        try:
            n = one_req(NATIVE, req_m, [ev_a, ev_b])
            w = one_req(WASM, req_m, [ev_a, ev_b])
            check("merge 响应逐字节一致", sha(n) == sha(w), diff_field(n, w))
        except RuntimeError as e:
            check("merge 双端响应可得", False, str(e)[:100])

    # ── S4: 幂等重放差分（同 E 二次 import 的 hash 与首次一致，两端互比）──
    print("\n--- S4: idempotent re-import ---")
    if ev_a:
        for label, cmd in (("native", NATIVE), ("wasm", WASM)):
            h1 = one_req(cmd, data_req("state_hash", "diff-unicode"), [ev_a])
            h2 = one_req(cmd, data_req("state_hash", "diff-unicode"), [ev_a])
            check(f"幂等重放 hash 稳定 [{label}]", h1 == h2)
        n = one_req(NATIVE, data_req("state_hash", "diff-unicode"), [ev_a])
        w = one_req(WASM, data_req("state_hash", "diff-unicode"), [ev_a])
        check("幂等重放 hash 跨 target 一致", sha(n) == sha(w))

    print(f"\n=== cross-target probe {'ALL PASS' if passed else 'FAILED'} ===")
    print("  (js target 由内核级 wbtest 锚覆盖：loomdb/cross_target_wbtest.mbt 经 moon test --target js)")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
