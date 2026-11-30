"""LoomDB host SDK: filesystem storage plus the native JSON bridge."""

from __future__ import annotations

import json
import os
import subprocess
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

    def call(self, payload: dict[str, Any]) -> dict[str, Any]:
        proc = subprocess.run(
            [str(self.path), json.dumps(payload, separators=(",", ":"))],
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


class FileStore:
    def __init__(self, root: str | Path | None = None) -> None:
        self.root = Path(root) if root is not None else default_root()

    def task_dir(self, task: str) -> Path:
        return self.root / urllib.parse.quote(task, safe="")

    def events_path(self, task: str) -> Path:
        return self.task_dir(task) / "events.jsonl"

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
        return self.store.events(self.task)

    def state_hash(self) -> str:
        result = self.bridge.call(
            {"op": "events", "taskId": self.task, "agentId": self.agent, "data": self.events()}
        )
        return result["stateHash"]

    def _apply(self, ops: list[dict[str, Any]]) -> dict[str, Any]:
        result = self.bridge.call(
            {
                "op": "apply",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self.events(),
                "ops": ops,
            }
        )
        self.store.save_events(self.task, result["events"])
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

    def policy(self, key: str, value: str, enabled: bool = True, scope: str = "box") -> dict[str, Any]:
        return self._apply(
            [{"op": "set_policy", "key": key, "value": value, "enabled": enabled, "scope": scope}]
        )

    def permission(self, agent: str, access: str) -> dict[str, Any]:
        return self._apply([{"op": "set_permission", "agent": agent, "access": access}])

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
            "data": self.events(),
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
            {"op": "why", "taskId": self.task, "agentId": self.agent, "data": self.events(), "field": field}
        )["why"]

    def next_actions(self, agent: str | None = None) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "next", "taskId": self.task, "agentId": agent or self.agent, "data": self.events()}
        )["actions"]

    def health(self) -> dict[str, Any]:
        return self.bridge.call(
            {"op": "health", "taskId": self.task, "agentId": self.agent, "data": self.events()}
        )["health"]

    def check(self) -> dict[str, Any]:
        return self.health()

    def timeline(self) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "timeline", "taskId": self.task, "agentId": self.agent, "data": self.events()}
        )["timeline"]

    def causal(self) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "causal", "taskId": self.task, "agentId": self.agent, "data": self.events()}
        )["edges"]

    def audit(self) -> str:
        return self.bridge.call(
            {"op": "audit", "taskId": self.task, "agentId": self.agent, "data": self.events()}
        )["audit"]

    def merge(self, other: "LoomBox") -> dict[str, Any]:
        if other.task != self.task:
            raise LoomError("E_TASK_MISMATCH", f"{self.task} != {other.task}")
        result = self.bridge.call(
            {
                "op": "merge",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self.events(),
                "otherData": other.events(),
            }
        )
        self.store.save_events(self.task, result["events"])
        return result