#!/usr/bin/env python3
"""loombox: filesystem-backed LoomDB CLI."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sdk" / "python"))

from loomdb import Bridge, FileStore, LoomBox, LoomError, default_root  # noqa: E402


def dump(value: object) -> None:
    print(json.dumps(value, indent=2, ensure_ascii=False))


def open_box(args: argparse.Namespace, task: str, agent: str | None = None) -> LoomBox:
    return LoomBox.open(
        task,
        agent=agent or getattr(args, "agent", None),
        root=args.root,
        bridge=args.bridge,
    )


def print_check(task: str, health: dict[str, object]) -> bool:
    contradictions = int(health.get("contradictions", 0))
    stale = int(health.get("staleDecisions", 0))
    unlinked = int(health.get("unlinkedObservations", 0))
    ok = contradictions == 0 and stale == 0
    status = "ok" if ok else "FAIL"
    print(
        f"{task}: {status} contradictions={contradictions} "
        f"staleDecisions={stale} unlinkedObservations={unlinked}"
    )
    return ok


def command_create(args: argparse.Namespace) -> int:
    box = LoomBox.create(args.task, agent=args.agent, root=args.root, bridge=args.bridge)
    print(f"created {box.task} ({box.agent}) at {box.events_path}")
    return 0


def command_list(args: argparse.Namespace) -> int:
    boxes = LoomBox.list(args.root)
    if args.json:
        dump(boxes)
        return 0
    for meta in boxes:
        print(f"{meta.get('task', '')}\t{meta.get('agent', '')}")
    return 0


def command_write(args: argparse.Namespace) -> int:
    box = open_box(args, args.task)
    if args.command == "set":
        result = box.set(args.field, args.value)
    elif args.command == "fact":
        result = box.fact(args.subject, args.predicate, args.obj, source=args.source)
    elif args.command == "observe":
        result = box.observe(args.tool, args.status, args.summary, output_ref=args.output_ref)
    elif args.command == "decide":
        result = box.decide(
            args.question,
            args.choice,
            args.rationale,
            supersedes=args.supersedes,
            depends_on=args.depends,
        )
    elif args.command == "artifact":
        result = box.artifact(args.name, args.uri, args.content_hash)
    elif args.command == "policy":
        result = box.policy(args.key, args.value, enabled=not args.disabled, scope=args.scope)
    elif args.command == "permission":
        result = box.permission(args.agent_id, args.access)
    elif args.command == "retract-fact":
        result = box.retract_fact(args.subject, args.predicate)
    elif args.command == "retract-observation":
        result = box.retract_observation(args.id)
    elif args.command == "retract-artifact":
        result = box.retract_artifact(args.id)
    elif args.command == "retract-decision":
        result = box.retract_decision(args.id)
    elif args.command == "clear-field":
        result = box.clear_field(args.field)
    else:
        raise LoomError("E_INVALID_QUERY", args.command)
    if args.json:
        dump(result)
    else:
        print(f"ok {result['stateHash']}")
    return 0


def command_read(args: argparse.Namespace) -> int:
    box = open_box(args, args.task)
    if args.command == "events":
        print(box.events(), end="")
        return 0
    if args.command == "context":
        result = box.context(
            agent=args.agent,
            view=args.view,
            as_of=args.as_of,
            sort=args.sort,
        )
    elif args.command == "why":
        result = box.why(args.field)
    elif args.command == "next":
        result = box.next_actions(agent=args.agent)
    elif args.command == "timeline":
        result = box.timeline()
    elif args.command == "causal":
        result = box.causal()
    elif args.command == "audit":
        print(box.audit())
        return 0
    else:
        raise LoomError("E_INVALID_QUERY", args.command)
    dump(result)
    return 0


def command_check(args: argparse.Namespace) -> int:
    tasks: list[str] = []
    if args.all:
        tasks = [meta["task"] for meta in LoomBox.list(args.root)]
    elif args.task:
        tasks = [args.task]
    else:
        parser_error("check requires a task or --all")
    ok = True
    for task in tasks:
        health = open_box(args, task).health()
        ok = print_check(task, health) and ok
    return 0 if ok else 1


def command_merge(args: argparse.Namespace) -> int:
    box = open_box(args, args.task)
    other = LoomBox.open(args.other, agent=args.agent, root=args.root, bridge=args.bridge)
    result = box.merge(other)
    if args.json:
        dump(result)
    else:
        print(f"merged {args.task} with {args.other}: {result['stateHash']}")
    return 0


def command_path(args: argparse.Namespace) -> int:
    print(FileStore(args.root).events_path(args.task))
    return 0


def command_fork(args: argparse.Namespace) -> int:
    box = open_box(args, args.task)
    forked = box.fork(args.new_task)
    result = {
        "task": forked.task,
        "agent": forked.agent,
        "stateHash": forked.state_hash(),
        "eventsPath": str(forked.events_path),
    }
    if args.json:
        dump(result)
    else:
        print(f"forked {forked.task} ({forked.agent}) at {forked.events_path}")
    return 0


def command_snapshot(args: argparse.Namespace) -> int:
    box = open_box(args, args.task)
    result = box.snapshot(args.clock)
    if args.json:
        dump(result)
    else:
        print(
            f"snapshot {args.task} clock={result['clock']} "
            f"events={result['eventCount']} hash={result['stateHash']} "
            f"path={result['checkpointPath']}"
        )
    return 0


def parser_error(message: str) -> None:
    print(f"loombox: {message}", file=sys.stderr)
    raise SystemExit(2)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="loombox", description="LoomDB filesystem CLI")
    parser.add_argument("--root", default=str(default_root()), help="memory root (default .loombox)")
    parser.add_argument("--bridge", default=None, help="native bridge executable")
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    sub = parser.add_subparsers(dest="command", required=True)

    create = sub.add_parser("create")
    create.add_argument("task")
    create.add_argument("--agent", default="agent:planner")
    create.set_defaults(func=command_create)

    list_cmd = sub.add_parser("list")
    list_cmd.set_defaults(func=command_list)

    for name in ("set", "fact", "observe", "decide", "artifact", "policy", "permission"):
        command = sub.add_parser(name)
        command.add_argument("task")
        command.add_argument("--agent", default=None)
        if name == "set":
            command.add_argument("field")
            command.add_argument("value")
        elif name == "fact":
            command.add_argument("subject")
            command.add_argument("predicate")
            command.add_argument("obj")
            command.add_argument("--source", default=None)
        elif name == "observe":
            command.add_argument("tool")
            command.add_argument("status")
            command.add_argument("summary")
            command.add_argument("--output-ref", default=None)
        elif name == "decide":
            command.add_argument("question")
            command.add_argument("choice")
            command.add_argument("rationale")
            command.add_argument("--supersedes", default=None)
            command.add_argument("--depends", action="append", default=[])
        elif name == "artifact":
            command.add_argument("name")
            command.add_argument("uri")
            command.add_argument("content_hash")
        elif name == "policy":
            command.add_argument("key")
            command.add_argument("value")
            command.add_argument("--disabled", action="store_true")
            command.add_argument("--scope", default="box")
        elif name == "permission":
            command.add_argument("agent_id")
            command.add_argument("access", choices=["read", "write", "none"])
        command.set_defaults(func=command_write)

    for name in (
        "retract-fact",
        "retract-observation",
        "retract-artifact",
        "retract-decision",
        "clear-field",
    ):
        command = sub.add_parser(name)
        command.add_argument("task")
        command.add_argument("--agent", default=None)
        if name == "retract-fact":
            command.add_argument("subject")
            command.add_argument("predicate")
        elif name == "clear-field":
            command.add_argument("field")
        else:
            command.add_argument("id")
        command.set_defaults(func=command_write)

    for name in ("events", "context", "why", "next", "timeline", "causal", "audit"):
        command = sub.add_parser(name)
        command.add_argument("task")
        command.add_argument("--agent", default=None)
        if name == "context":
            command.add_argument("--view", default=None)
            command.add_argument("--as-of", default=None)
            command.add_argument("--sort", default=None)
        elif name == "why":
            command.add_argument("field")
        command.set_defaults(func=command_read)

    check = sub.add_parser("check")
    check.add_argument("task", nargs="?")
    check.add_argument("--all", action="store_true")
    check.add_argument("--agent", default=None)
    check.set_defaults(func=command_check)

    merge = sub.add_parser("merge")
    merge.add_argument("task")
    merge.add_argument("other")
    merge.add_argument("--agent", default=None)
    merge.set_defaults(func=command_merge)

    fork = sub.add_parser("fork")
    fork.add_argument("task")
    fork.add_argument("new_task")
    fork.add_argument("--agent", default=None)
    fork.set_defaults(func=command_fork)

    snapshot = sub.add_parser("snapshot")
    snapshot.add_argument("task")
    snapshot.add_argument("--clock", type=int, default=None)
    snapshot.add_argument("--agent", default=None)
    snapshot.set_defaults(func=command_snapshot)

    path = sub.add_parser("path")
    path.add_argument("task")
    path.set_defaults(func=command_path)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        args.bridge = Bridge(args.bridge)
        return int(args.func(args))
    except LoomError as error:
        print(f"loombox: {error}", file=sys.stderr)
        return 1
    except BrokenPipeError:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())