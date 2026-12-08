"""LoomDB host SDK: filesystem storage plus the native JSON bridge."""

from __future__ import annotations

import json
import os
import subprocess
import threading
import urllib.parse
from pathlib import Path
from typing import Any

DEFAULT_AGENT = "agent:planner"
DEFAULT_ROOT = Path(".loombox")


class LoomError(RuntimeError):
    def __init__(self, code: str, message: str = "") -> None:
        self.code = code
        self.message = message or code
        super().__init__(f"{code}: {message}" if message else code)


def default_root() -> Path:
    return Path(os.environ.get("LOOMBOX_ROOT", str(DEFAULT_ROOT)))


def bridge_candidates() -> list[Path]:
    here = Path(__file__).resolve()
    repo = here.parents[3]
    return [
        repo / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe",
        repo / "dist" / "loombox-bridge",
        Path("loombox-bridge"),
    ]


# ──────────────────────────────────────────────────────────────
# Bridge: 长驻进程，stdin/stdout JSON RPC
#
# 为什么不用每 subprocess.run()？
#   每 spawn + argv 解析 + exit 约 5-8ms。LoomDB 读操作（context/timeline/
#   state_hash）每次调 bridge 都要重建 Box。长驻进程可以：
#   1. 消除 spawn 开销
#   2. （后续扩展）bridge 内按 task_id 缓存 Box，读操作秒回
# ──────────────────────────────────────────────────────────────


class Bridge:
    def __init__(self, path: str | Path | None = None) -> None:
        configured = path or os.environ.get("LOOMBOX_BRIDGE")
        self.path = Path(configured) if configured else next(
            (item for item in bridge_candidates() if item.exists()), None
        )
        if self.path is None or not self.path.exists():
            raise LoomError(
                "E_BRIDGE_MISSING",
                "build the native bridge with: moon build cmd/bridge --target native --release",
            )
        self._proc: subprocess.Popen[str] | None = None
        self._lock = threading.Lock()
        self._use_persistent = os.environ.get("LOOMBOX_BRIDGE_PERSISTENT", "1") != "0"
        self._cache_tasks: set[str] = set()  # 已知在 bridge BoxCache 里的 task_id

    # ── 进程管理 ────────────────────────────────────────────────

    def _ensure_running(self) -> None:
        if self._proc is not None and self._proc.poll() is None:
            return
        # 新进程的 BoxCache 为空：本地缓存的 task 标记必须失效，否则会错误省略 data
        # 导致 bridge 用空 box 覆盖真实状态。
        self._cache_tasks.clear()
        # 先试一次性（传 argv JSON），不支持 stdin 协议时回退
        self._proc = subprocess.Popen(
            [str(self.path)],  # 无 argv → 走 stdin 模式（空命令行）
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,  # line buffered
        )

    def is_cached(self, task_id: str) -> bool:
        """当前持久进程是否已缓存该 task 的 box（命中则可省略 data 传输）。"""
        if not self._use_persistent or not task_id:
            return False
        if self._proc is None or self._proc.poll() is not None:
            return False
        return task_id in self._cache_tasks

    def close(self) -> None:
        if self._proc is not None:
            try:
                assert self._proc.stdin is not None
                self._proc.stdin.write("exit\n")
                self._proc.stdin.flush()
                self._proc.wait(timeout=2)
            except Exception:  # noqa: BLE001
                try:
                    self._proc.kill()
                except Exception:  # noqa: BLE001
                    pass
            self._proc = None

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:  # noqa: BLE001
            pass

    # ── 两种调用模式 ─────────────────────────────────────────────

    DATA_VIA_STDIN = "@@stdin"  # bridge 协议：events JSONL 从 stdin 单独传

    def call(self, payload: dict[str, Any]) -> dict[str, Any]:
        """发 JSON 请求，收 JSON 响应。

        - data 字段自动走 stdin（不嵌 argv）
        - 空 events 不传 data（bridge 用 BoxCache / create_box）
        - 非 reload + 已知 cache hit → 不传 data（bridge cache hit 时完全忽略 data）
        - 响应里的 cacheHit 自动更新本地 _cache_tasks 状态
        """
        task_id = payload.get("taskId", "")
        if self._use_persistent:
            try:
                result = self._call_persistent(payload)
                self._update_cache_state(task_id, result)
                return result
            except LoomError as error:
                # 仅“桥接级”故障才回退 one-shot；应用级错误（权限/校验等）直接抛出，
                # 避免回退重发导致丢 data 或重复 apply。
                if error.code not in ("E_BRIDGE_FAILED", "E_BRIDGE_RESTARTED"):
                    raise
                self.close()
                self._use_persistent = False
            except Exception:  # noqa: BLE001
                self.close()
                self._use_persistent = False
        result = self._call_one_shot(payload)
        self._update_cache_state(task_id, result)
        return result

    def _prepare_request(
        self, payload: dict[str, Any], force_data: bool = False
    ) -> tuple[str, list[str]]:
        """拆分 payload：返回 (payload_json_line, data_segments)。

        - 空 events 不传；已知 task 在 bridge cache 且非 reload → 不传 data
        - otherData 作为独立 stdin 段传输，避免大字符串嵌入 JSON 行被二次转义
        """
        payload = dict(payload)  # 不修改调用方入参（回退 one-shot 时仍需原始 data）
        # 声明协议版本：bridge 协议 v2 下 apply 仅回传增量 appendedEvents。
        # 旧 bridge 忽略未知字段，仍按旧行为返回全量 events（能力探测降级）。
        payload.setdefault("protocolVersion", 2)
        task_id = payload.get("taskId", "")
        reload_flag = bool(payload.get("reload"))
        segments: list[str] = []

        data = payload.pop("data", None)
        has_events = bool(data and data.strip())  # 空字符串也视为无 data
        send_data = (
            force_data
            or reload_flag
            or (task_id not in self._cache_tasks)  # 首次 call / cache miss：必须传
        )
        send_data = send_data and has_events
        if send_data:
            payload["data"] = self.DATA_VIA_STDIN
            segments.append(data)

        other = payload.pop("otherData", None)
        if other and other.strip():
            payload["otherData"] = self.DATA_VIA_STDIN
            segments.append(other)

        return json.dumps(payload, separators=(",", ":")), segments

    @staticmethod
    def _encode_segments(segments: list[str]) -> str:
        """把各数据段编码为 request 行之后的 stdin 负载（每段以独立 __END__ 结束）。"""
        return "".join(seg + "\n__END__\n" for seg in segments)

    def _call_persistent(
        self, payload: dict[str, Any], force_data: bool = False
    ) -> dict[str, Any]:
        with self._lock:
            self._ensure_running()
            assert self._proc is not None
            assert self._proc.stdin is not None and self._proc.stdout is not None
            request, segments = self._prepare_request(payload, force_data)
            body = request + "\n"
            if segments:
                body += self._encode_segments(segments)
            self._proc.stdin.write(body)
            self._proc.stdin.flush()
            line = self._proc.stdout.readline()
            if not line:
                stderr = self._proc.stderr.read() if self._proc.stderr else ""
                raise LoomError("E_BRIDGE_FAILED", f"bridge exited. stderr: {stderr.strip()}")
        try:
            result = json.loads(line)
        except json.JSONDecodeError as exc:
            raise LoomError("E_BRIDGE_FAILED", f"bad json: {line.strip()}") from exc
        if not result.get("ok"):
            raise LoomError(result.get("code", "E_BRIDGE_FAILED"))
        return result

    def _call_one_shot(self, payload: dict[str, Any]) -> dict[str, Any]:
        request, segments = self._prepare_request(payload)
        input_text = self._encode_segments(segments) if segments else None
        proc = subprocess.run(
            [str(self.path), request],
            input=input_text,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise LoomError("E_BRIDGE_FAILED", proc.stderr.strip() or proc.stdout.strip())
        lines = [line for line in proc.stdout.splitlines() if line.strip()]
        if not lines:
            raise LoomError("E_BRIDGE_FAILED", "bridge returned no output")
        try:
            result = json.loads(lines[-1])
        except json.JSONDecodeError as error:
            raise LoomError("E_BRIDGE_FAILED", str(error)) from error
        if not result.get("ok"):
            raise LoomError(result.get("code", "E_BRIDGE_FAILED"))
        return result

    def _update_cache_state(self, task_id: str, result: dict[str, Any]) -> None:
        """根据 bridge 返回的 cacheHit 字段更新本地 _cache_tasks。"""
        if not task_id:
            return
        if result.get("cacheHit"):
            self._cache_tasks.add(task_id)
        else:
            # cache miss → 可能是第一次 call 或 reload → 也加进 set（下次就 hit 了）
            self._cache_tasks.add(task_id)


class FileStore:
    def __init__(self, root: str | Path | None = None) -> None:
        self.root = Path(root) if root is not None else default_root()

    def task_dir(self, task: str) -> Path:
        if not task or task in (".", ".."):
            raise LoomError("E_INVALID_ARGUMENT", f"invalid task name: {task}")
        return self.root / urllib.parse.quote(task, safe="")

    def events_path(self, task: str) -> Path:
        return self.task_dir(task) / "events.jsonl"

    def checkpoint_path(self, task: str) -> Path:
        return self.task_dir(task) / "checkpoint.json"

    def checkpoint_events_path(self, task: str) -> Path:
        return self.task_dir(task) / "checkpoint.events.jsonl"

    def metadata_path(self, task: str) -> Path:
        return self.task_dir(task) / "box.json"

    def create(self, task: str, agent: str) -> None:
        directory = self.task_dir(task)
        if (directory / "box.json").exists():
            raise LoomError("E_BOX_EXISTS", task)
        directory.mkdir(parents=True, exist_ok=True)
        (directory / "box.json").write_text(
            json.dumps({"task": task, "agent": agent}, indent=2) + "\n",
            encoding="utf-8",
        )
        (directory / "events.jsonl").write_text("", encoding="utf-8")

    def metadata(self, task: str) -> dict[str, str]:
        path = self.metadata_path(task)
        if not path.exists():
            raise LoomError("E_TASK_NOT_FOUND", task)
        return json.loads(path.read_text(encoding="utf-8"))

    def events(self, task: str) -> str:
        path = self.events_path(task)
        if not path.exists():
            raise LoomError("E_TASK_NOT_FOUND", task)
        return path.read_text(encoding="utf-8")

    def save_events(self, task: str, events: str) -> None:
        self.events_path(task).write_text(events, encoding="utf-8")

    # ── 完整快照（含 base）持久化 ───────────────────────────────

    def snapshot_path(self, task: str) -> Path:
        return self.task_dir(task) / "box.snapshot"

    def has_snapshot(self, task: str) -> bool:
        return self.snapshot_path(task).exists()

    def snapshot(self, task: str) -> str:
        return self.snapshot_path(task).read_text(encoding="utf-8")

    def save_snapshot(self, task: str, snapshot: str | None) -> None:
        if snapshot is None:
            # 无 compact 基座时 bridge 省略 snapshot；删除可能陈旧的旧文件，
            # 避免 _data() 误用过期快照（后续回退到 events.jsonl）。
            try:
                self.snapshot_path(task).unlink()
            except FileNotFoundError:
                pass
            return
        self.snapshot_path(task).write_text(snapshot, encoding="utf-8")

    # ── checkpoint 管理 ──────────────────────────────────────────

    def has_checkpoint(self, task: str) -> bool:
        return self.checkpoint_path(task).exists() and self.checkpoint_events_path(task).exists()

    def read_checkpoint(self, task: str) -> dict[str, Any]:
        """返回 checkpoint.json 的内容，或 raise E_NO_CHECKPOINT。"""
        path = self.checkpoint_path(task)
        if not path.exists():
            raise LoomError("E_NO_CHECKPOINT", task)
        return json.loads(path.read_text(encoding="utf-8"))

    def delta_events(self, task: str) -> str:
        """返回 events.jsonl 中 clock > checkpoint.clock 的部分（JSONL 字符串）。
        若没有 checkpoint，返回完整 events。"""
        if not self.has_checkpoint(task):
            return self.events(task)
        cp = self.read_checkpoint(task)
        cp_clock: int = cp.get("clock", 0)
        delta_lines = [
            line for line in self.events(task).splitlines()
            if line.strip() and json.loads(line).get("clock", 0) > cp_clock
        ]
        return "\n".join(delta_lines)

    def write_checkpoint(self, task: str, clock: int, checkpoint_events: str,
                         state_hash: str | None = None) -> dict[str, Any]:
        """写 checkpoint.json + checkpoint.events.jsonl，返回 checkpoint dict。"""
        directory = self.task_dir(task)
        directory.mkdir(parents=True, exist_ok=True)
        cp = {
            "task": task,
            "clock": clock,
            "timestamp": int(os.path.getmtime(self.events_path(task))) if self.events_path(task).exists() else 0,
        }
        if state_hash:
            cp["stateHash"] = state_hash
        self.checkpoint_path(task).write_text(
            json.dumps(cp, indent=2) + "\n", encoding="utf-8"
        )
        self.checkpoint_events_path(task).write_text(checkpoint_events, encoding="utf-8")
        return cp

    def clear_checkpoint(self, task: str) -> None:
        for p in (self.checkpoint_path(task), self.checkpoint_events_path(task)):
            try:
                p.unlink()
            except FileNotFoundError:
                pass

    def list(self) -> list[dict[str, str]]:
        if not self.root.exists():
            return []
        boxes = []
        for path in sorted(self.root.iterdir()):
            meta = path / "box.json"
            if meta.is_file():
                boxes.append(json.loads(meta.read_text(encoding="utf-8")))
        return sorted(boxes, key=lambda item: item.get("task", ""))


class LoomBox:
    def __init__(
        self,
        store: FileStore,
        task: str,
        agent: str,
        bridge: Bridge,
    ) -> None:
        self.store = store
        self.task = task
        self.agent = agent
        self.bridge = bridge
        # 事件缓存：避免每次 bridge.call 都读磁盘 + 传相同字符串
        self._events_cache: str | None = None
        self._events_cache_mtime: float = 0.0

    @classmethod
    def create(
        cls,
        task: str,
        agent: str = DEFAULT_AGENT,
        root: str | Path | None = None,
        bridge: Bridge | None = None,
    ) -> "LoomBox":
        store = FileStore(root)
        store.create(task, agent)
        return cls(store, task, agent, bridge or Bridge())

    @classmethod
    def open(
        cls,
        task: str,
        agent: str | None = None,
        root: str | Path | None = None,
        bridge: Bridge | None = None,
    ) -> "LoomBox":
        store = FileStore(root)
        meta = store.metadata(task)
        return cls(store, task, agent or meta.get("agent", DEFAULT_AGENT), bridge or Bridge())

    @classmethod
    def list(
        cls,
        root: str | Path | None = None,
    ) -> list[dict[str, str]]:
        return FileStore(root).list()

    @property
    def events_path(self) -> Path:
        return self.store.events_path(self.task)

    def events(self) -> str:
        """带缓存：同文件 mtime 未变则复用内存中的 events 字符串。"""
        path = self.events_path
        try:
            mtime = path.stat().st_mtime
        except FileNotFoundError:
            mtime = 0.0
        if self._events_cache is not None and mtime == self._events_cache_mtime:
            return self._events_cache
        self._events_cache = path.read_text(encoding="utf-8")
        self._events_cache_mtime = mtime
        return self._events_cache

    def _invalidate_events_cache(self) -> None:
        """写操作后：缓存置空，下次读自动同步磁盘。"""
        self._events_cache = None
        self._events_cache_mtime = 0.0

    def _data(self) -> str:
        """传给 bridge 的加载数据：优先完整快照（含 base），回退事件 JSONL。"""
        if self.store.has_snapshot(self.task):
            return self.store.snapshot(self.task)
        return self.events()

    def _request_data(self) -> str:
        """构造请求时的 data。

        bridge 持久进程已缓存该 box（且非 reload）时直接返回空串：
        bridge 的 cache hit 完全忽略 data，读取整份快照只是无谓的磁盘 IO。
        cache miss / 非持久模式 / 进程重启后一律回退到真实数据。
        """
        if self.bridge.is_cached(self.task):
            return ""
        return self._data()

    def state_hash(self) -> str:
        result = self.bridge.call(
            {"op": "state_hash", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )
        return result["stateHash"]

    def _apply(self, ops: list[dict[str, Any]]) -> dict[str, Any]:
        result = self.bridge.call(
            {
                "op": "apply",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
                "ops": ops,
            }
        )
        appended = result.get("appendedEvents")
        if appended is not None:
            # 协议 v2：bridge 只回传本次新增事件 → 追加写本地 events.jsonl，O(增量)，
            # 避免全量覆盖写盘 O(N²)。写入内容与 bridge 的 store 尾部严格一致。
            if appended:
                with open(self.events_path, "a", encoding="utf-8") as handle:
                    handle.write(appended)
            # 缓存置空：下次 _data() 按需从磁盘读取（bridge cache 命中时不读）
            self._events_cache = None
            self._events_cache_mtime = 0.0
        else:
            # 旧 bridge：回退全量覆盖
            self.store.save_events(self.task, result["events"])
            self._events_cache = result["events"]
            try:
                self._events_cache_mtime = self.events_path.stat().st_mtime
            except FileNotFoundError:
                self._events_cache_mtime = 0.0
        self.store.save_snapshot(self.task, result.get("snapshot"))
        return result

    def set(self, field: str, value: str) -> dict[str, Any]:
        return self._apply([{"op": "set_task", "field": field, "value": value}])

    def fact(
        self,
        subject: str,
        predicate: str,
        obj: str,
        source: str | None = None,
    ) -> dict[str, Any]:
        op: dict[str, Any] = {
            "op": "put_fact",
            "subject": subject,
            "predicate": predicate,
            "object": obj,
        }
        if source:
            op["source"] = source
        return self._apply([op])

    def observe(
        self,
        tool: str,
        status: str,
        summary: str,
        output_ref: str | None = None,
    ) -> dict[str, Any]:
        op: dict[str, Any] = {
            "op": "add_observation",
            "tool": tool,
            "status": status,
            "summary": summary,
        }
        if output_ref:
            op["outputRef"] = output_ref
        return self._apply([op])

    def decide(
        self,
        question: str,
        choice: str,
        rationale: str,
        supersedes: str | None = None,
        depends_on: list[str] | None = None,
    ) -> dict[str, Any]:
        op: dict[str, Any] = {
            "op": "add_decision",
            "question": question,
            "choice": choice,
            "rationale": rationale,
        }
        if supersedes:
            op["supersedes"] = supersedes
        if depends_on:
            op["dependsOn"] = depends_on
        return self._apply([op])

    def artifact(self, name: str, uri: str, content_hash: str) -> dict[str, Any]:
        return self._apply(
            [{"op": "add_artifact", "name": name, "uri": uri, "contentHash": content_hash}]
        )

    def retract_fact(self, subject: str, predicate: str) -> dict[str, Any]:
        return self._apply(
            [{"op": "retract_fact", "subject": subject, "predicate": predicate}]
        )

    def retract_observation(self, observation_id: str) -> dict[str, Any]:
        return self._apply(
            [{"op": "retract_observation", "observationId": observation_id}]
        )

    def retract_artifact(self, artifact_id: str) -> dict[str, Any]:
        return self._apply([{"op": "retract_artifact", "artifactId": artifact_id}])

    def retract_decision(self, decision_id: str) -> dict[str, Any]:
        return self._apply([{"op": "retract_decision", "decisionId": decision_id}])

    def clear_field(self, field: str) -> dict[str, Any]:
        return self._apply([{"op": "clear_task_field", "field": field}])

    def policy(self, key: str, value: str, enabled: bool = True, scope: str = "box") -> dict[str, Any]:
        return self._apply(
            [{"op": "set_policy", "key": key, "value": value, "enabled": enabled, "scope": scope}]
        )

    def permission(self, agent: str, access: str) -> dict[str, Any]:
        return self._apply([{"op": "set_permission", "agent": agent, "access": access}])

    def sensitive(self, field: str, sensitive: bool = True) -> dict[str, Any]:
        return self._apply([{"op": "set_sensitive", "field": field, "sensitive": bool(sensitive)}])

    def visibility(self, field: str, agent: str, visible: bool = True) -> dict[str, Any]:
        return self._apply(
            [{"op": "set_field_visibility", "field": field, "agent": agent, "visible": bool(visible)}]
        )

    def context(
        self,
        agent: str | None = None,
        view: str | None = None,
        as_of: str | None = None,
        sort: str | None = None,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "op": "context",
            "taskId": self.task,
            "agentId": agent or self.agent,
            "data": self._request_data(),
        }
        if view:
            payload["view"] = view
        if as_of:
            payload["asOf"] = as_of
        if sort:
            payload["sort"] = sort
        return self.bridge.call(payload)["context"]

    def why(self, field: str) -> dict[str, Any]:
        return self.bridge.call(
            {"op": "why", "taskId": self.task, "agentId": self.agent, "data": self._request_data(), "field": field}
        )["why"]

    def next_actions(self, agent: str | None = None) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "next", "taskId": self.task, "agentId": agent or self.agent, "data": self._request_data()}
        )["actions"]

    def health(self) -> dict[str, Any]:
        return self.bridge.call(
            {"op": "health", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["health"]

    def check(self) -> dict[str, Any]:
        return self.health()

    def timeline(self) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "timeline", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["timeline"]

    def causal(self) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "causal", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["edges"]

    def audit(self) -> str:
        return self.bridge.call(
            {"op": "audit", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["audit"]

    def merge(self, other: "LoomBox") -> dict[str, Any]:
        result = self.bridge.call(
            {
                "op": "merge",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
                "otherData": other._data(),
                "otherTaskId": other.task,
            }
        )
        self.store.save_events(self.task, result["events"])
        self.store.save_snapshot(self.task, result.get("snapshot"))
        self._events_cache = result["events"]
        try:
            self._events_cache_mtime = self.events_path.stat().st_mtime
        except FileNotFoundError:
            self._events_cache_mtime = 0.0
        return result

    def fork(self, new_task_id: str) -> "LoomBox":
        """Fork 当前 box 到一个新 task_id，事件和派生状态自动重写。

        等价于先 save_events() 再在新 task_id 上 import，但 fork 保留
        template / slots / Lamport clock 等元信息，是三方合并前的标准准备。
        """
        if not new_task_id or new_task_id == self.task:
            raise LoomError("E_INVALID_ARGUMENT", f"new_task_id must differ from {self.task!r}")
        result = self.bridge.call(
            {
                "op": "fork",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
                "newTaskId": new_task_id,
            }
        )
        # fork 返回的 events JSONL 写入新 task 的 events.jsonl + box.json
        fork_dir = self.store.task_dir(new_task_id)
        fork_dir.mkdir(parents=True, exist_ok=True)
        # box.json：让 LoomBox.open() 能找到这个 task
        (fork_dir / "box.json").write_text(
            json.dumps({"task": new_task_id, "agent": self.agent}, indent=2) + "\n",
            encoding="utf-8",
        )
        self.store.save_events(new_task_id, result["events"])
        self.store.save_snapshot(new_task_id, result.get("snapshot"))
        # 返回新 LoomBox 实例（同一 store + bridge）
        forked = LoomBox(self.store, new_task_id, self.agent, self.bridge)
        fork_path = self.store.events_path(new_task_id)
        forked._events_cache = result["events"]
        try:
            forked._events_cache_mtime = fork_path.stat().st_mtime
        except FileNotFoundError:
            forked._events_cache_mtime = 0.0
        return forked

    # ── 增量快照 / delta restore ────────────────────────────────

    def snapshot(self, clock: int | None = None) -> dict[str, Any]:
        """为当前 box 做 checkpoint。

        若 clock=None，使用 bridge 缓存里的最新 clock。
        返回 dict：{clock, stateHash, checkpoint (JSONL), delta (JSONL), checkpointPath}
        同时把 checkpoint.json + checkpoint.events.jsonl 写入磁盘。
        """
        result = self.bridge.call(
            {
                "op": "snapshot",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._data(),
                "reload": True,
                **({"clock": clock} if clock is not None else {}),
            }
        )
        cp_clock: int = int(result["clock"])
        # 写 checkpoint 到磁盘
        self.store.write_checkpoint(
            self.task,
            clock=cp_clock,
            checkpoint_events=result["checkpoint"],
            state_hash=result.get("stateHash"),
        )
        self.store.save_snapshot(self.task, result.get("snapshot"))
        return {
            "clock": cp_clock,
            "stateHash": result.get("stateHash", ""),
            "checkpoint": result["checkpoint"],
            "delta": result["delta"],
            "checkpointPath": str(self.store.checkpoint_path(self.task)),
            "eventCount": int(result.get("eventCount", 0)),
        }

    def restore_from_checkpoint(self) -> dict[str, Any]:
        """从磁盘 checkpoint + events.jsonl 中 delta 重建 box。

        流程：读取 checkpoint.json → checkpoint.events.jsonl + events.jsonl 中
        clock > checkpoint.clock 的部分 → bridge restore_checkpoint → 更新 events.jsonl
        返回 dict：{stateHash, clock, eventCount}
        """
        if not self.store.has_checkpoint(self.task):
            raise LoomError("E_NO_CHECKPOINT", self.task)
        checkpoint_events = self.store.checkpoint_events_path(self.task).read_text(encoding="utf-8")
        delta = self.store.delta_events(self.task)
        result = self.bridge.call(
            {
                "op": "restore_checkpoint",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._data(),  # 传给 _prepare_request 做 bridge cache 同步
                "reload": True,
                "checkpoint": checkpoint_events,
                "delta": delta,
            }
        )
        # restore_checkpoint 返回完整 events → 覆盖写磁盘
        self.store.save_events(self.task, result["events"])
        self.store.save_snapshot(self.task, result.get("snapshot"))
        self._events_cache = result["events"]
        try:
            self._events_cache_mtime = self.events_path.stat().st_mtime
        except FileNotFoundError:
            self._events_cache_mtime = 0.0
        # checkpoint 现在已经不再是 checkpoint 了——delta 被吸收，清除旧 checkpoint
        self.store.clear_checkpoint(self.task)
        return {
            "stateHash": result["stateHash"],
            "clock": int(result["clock"]),
            "eventCount": len(result["events"].splitlines()),
        }
