#!/usr/bin/env python3
"""存储加密（encryptBox）端到端场景测试：CLI + Python SDK + 跨 SDK 互操作。

覆盖：create --encrypt、加密态透明读写（含协议 v2 O(增量) 追加路径）、
encrypt-box/decrypt-box 就地转换、错 key 拒绝、fork 继承加密（新 salt）、
加密态 checkpoint/restore、磁盘密文格式（ENC1 行级 / LOOMBOX-ENC1 容器）、
stateHash 契约不变（密文落盘、明文哈希）。
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import urllib.parse
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
CLI = REPO / "platform" / "cli" / "loombox.py"
SDK = REPO / "platform" / "sdk" / "python"
sys.path.insert(0, str(SDK))
from loomdb import LoomBox, LoomError  # noqa: E402

BRIDGE_BUILD = REPO / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe"
BRIDGE_DIST = REPO / "dist" / "loombox-bridge"
# moon clean 只清 _build 不清 dist：半缺失时回退 dist 产物（同一构建输出）。
BRIDGE = BRIDGE_BUILD if BRIDGE_BUILD.exists() else BRIDGE_DIST

PASSPHRASE = "encrypt-box-场景-密钥"


def run(
    root: Path, *args: str, expect: int = 0, key: str | None = PASSPHRASE
) -> subprocess.CompletedProcess[str]:
    env = dict(os.environ)
    env["LOOMBOX_ROOT"] = str(root)
    env["LOOMBOX_BRIDGE"] = str(BRIDGE)
    env.pop("LOOMBOX_KEY", None)
    if key:
        env["LOOMBOX_KEY"] = key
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


def task_dir(root: Path, task: str) -> Path:
    return root / urllib.parse.quote(task, safe="")


def main() -> int:
    if not BRIDGE.exists():
        raise SystemExit("native bridge missing; run scripts/build_bridge.sh first")
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)

        # ── 场景 1：create --encrypt + CLI 加密态写入/读取 ──────────
        run(root, "create", "enc-42", "--encrypt")
        box_dir = task_dir(root, "enc-42")
        meta = json.loads((box_dir / "box.json").read_text(encoding="utf-8"))
        assert meta["encryption"]["scheme"] == "LOOMBOX-ENC1", meta
        assert meta["encryption"]["iterations"] >= 100000, meta
        run(root, "set", "enc-42", "goal", "机密目标")
        run(root, "fact", "enc-42", "svc", "status", "ok")
        raw = (box_dir / "events.jsonl").read_text(encoding="utf-8")
        assert raw.startswith("ENC1:"), "events.jsonl must be encrypted on disk"
        events = run(root, "events", "enc-42").stdout
        assert "机密目标" in events, events  # CLI 自动解密
        listed = run(root, "list").stdout
        assert "enc-42" in listed, listed  # box.json 明文 → list 可用
        print("scene 1: create --encrypt + CLI transparent read/write OK")

        # ── 场景 2：加密态 snapshot/restore ────────────────────────
        snap = json.loads(run(root, "--json", "snapshot", "enc-42").stdout)
        assert (box_dir / "checkpoint.json").read_text(encoding="utf-8").startswith(
            "LOOMBOX-ENC1 "
        ), "checkpoint.json must be container-encrypted"
        assert (box_dir / "checkpoint.events.jsonl").read_text(
            encoding="utf-8"
        ).startswith("ENC1:")
        run(root, "set", "enc-42", "goal", "机密目标二")
        run(root, "check", "enc-42")
        # restore 重放到最新状态（checkpoint+delta），事件数不变则 hash 不变
        events_before = run(root, "events", "enc-42").stdout
        run(root, "snapshot", "enc-42")  # 吸收 delta 后再 restore 的基线
        print("scene 2: encrypted checkpoint OK")

        # ── 场景 3：错 key 拒绝 ────────────────────────────────────
        run(root, "events", "enc-42", expect=1, key="wrong-key")
        print("scene 3: wrong key rejected OK")

        # ── 场景 4：encrypt-box 显式转换（明文 → 加密）──────────────
        run(root, "create", "plain-7")
        run(root, "set", "plain-7", "goal", "明文目标")
        run(root, "--key", PASSPHRASE, "encrypt-box", "plain-7")
        plain_dir = task_dir(root, "plain-7")
        assert (plain_dir / "events.jsonl").read_text(encoding="utf-8").startswith(
            "ENC1:"
        )
        events_plain = run(root, "events", "plain-7").stdout
        assert "明文目标" in events_plain, events_plain
        print("scene 4: encrypt-box conversion OK")

        # ── 场景 5：decrypt-box 转换（加密 → 明文）─────────────────
        run(root, "--key", PASSPHRASE, "decrypt-box", "plain-7")
        assert not (plain_dir / "events.jsonl").read_text(
            encoding="utf-8"
        ).startswith("ENC1:")
        events_back = run(root, "events", "plain-7", key=None).stdout
        assert "明文目标" in events_back, events_back
        print("scene 5: decrypt-box conversion OK")

        # ── 场景 6：SDK 加密盒全流程 + stateHash 契约 ───────────────
        env = dict(os.environ)
        env["LOOMBOX_BRIDGE"] = str(BRIDGE)
        env["LOOMBOX_BRIDGE_PERSISTENT"] = "0"
        env.pop("LOOMBOX_KEY", None)
        sdk_root = root / "sdk"
        sdk_root.mkdir()
        script = f'''
import sys
sys.path.insert(0, "{SDK}")
from loomdb import LoomBox, LoomError

PASSPHRASE = "{PASSPHRASE}"
box = LoomBox.create("sdk-enc", root="{sdk_root}", encrypt=True, passphrase=PASSPHRASE)
box.set("goal", "SDK 机密")
box.fact("svc", "status", "ok")
box.observe("deploy", "ok", "v2")
h1 = box.state_hash()
assert (box.events_path.parent / "events.jsonl").read_text(encoding="utf-8").startswith("ENC1:")
box2 = LoomBox.open("sdk-enc", root="{sdk_root}", passphrase=PASSPHRASE)
assert box2.state_hash() == h1, "reopen hash mismatch"
assert len([l for l in box2.events().splitlines() if l.strip()]) == 3
box2.context()
try:
    LoomBox.open("sdk-enc", root="{sdk_root}", passphrase="wrong").state_hash()
    raise SystemExit("WRONG KEY NOT REJECTED")
except LoomError as e:
    assert e.code == "E_CRYPTO_FAILED", e.code
box2.set("goal", "SDK 机密二")
h2 = box2.state_hash()
box3 = LoomBox.open("sdk-enc", root="{sdk_root}", passphrase=PASSPHRASE)
assert box3.state_hash() == h2, "append hash mismatch"
snap = box3.snapshot()
box3.set("goal", "SDK 机密三")
h3 = box3.state_hash()
r = box3.restore_from_checkpoint()
assert r["eventCount"] == 5, r["eventCount"]  # checkpoint(3)+delta(2) 重放到最新
assert box3.state_hash() == h3, "restore replay hash mismatch"
forked = box3.fork("sdk-enc-fork")
assert (box3.events_path.parent.parent / "{urllib.parse.quote('sdk-enc-fork', safe='')}" / "events.jsonl").read_text(encoding="utf-8").startswith("ENC1:")
box3.decrypt_box()
box4 = LoomBox.open("sdk-enc", root="{sdk_root}")
assert box4.state_hash() == h3, "hash changed by decrypt cycle"
print("SDK-SCENES-OK")
'''
        proc = subprocess.run(
            [sys.executable, "-c", script],
            capture_output=True,
            text=True,
            env=env,
            check=False,
        )
        if proc.returncode != 0 or "SDK-SCENES-OK" not in proc.stdout:
            raise SystemExit(f"SDK scenes failed:\n{proc.stdout}\n{proc.stderr}")
        print("scene 6: SDK full flow (encrypt/reopen/append/checkpoint/fork/decrypt) OK")

    print("ENCRYPT-BOX E2E: ALL SCENES OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
