#!/usr/bin/env python3
"""loombox: filesystem-backed LoomDB CLI."""

from __future__ import annotations

import argparse
import contextlib
import getpass
import io
import json
import os
import shlex
import socket
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "sdk" / "python"))

from loomdb import Bridge, FileStore, LoomBox, LoomError, default_root  # noqa: E402


def dump(value: object) -> None:
    print(json.dumps(value, indent=2, ensure_ascii=False))


def resolve_passphrase(args: argparse.Namespace, required: bool = False) -> str | None:
    """加密 passphrase：--key > LOOMBOX_KEY > 交互输入（required 且 TTY 时）。"""
    key = getattr(args, "key", None) or os.environ.get("LOOMBOX_KEY")
    if key:
        return key
    if not required:
        return None
    if not sys.stdin.isatty():
        raise LoomError(
            "E_KEY_REQUIRED",
            "no passphrase available (set --key or LOOMBOX_KEY)",
        )
    key = getpass.getpass("passphrase: ")
    if not key:
        raise LoomError("E_KEY_REQUIRED", "passphrase is empty")
    return key


def open_box(args: argparse.Namespace, task: str, agent: str | None = None) -> LoomBox:
    return LoomBox.open(
        task,
        agent=agent or getattr(args, "agent", None),
        root=args.root,
        bridge=args.bridge,
        passphrase=resolve_passphrase(args),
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
    encrypt = bool(args.encrypt)
    passphrase = resolve_passphrase(args, required=encrypt)
    box = LoomBox.create(
        args.task,
        agent=args.agent,
        root=args.root,
        bridge=args.bridge,
        encrypt=encrypt,
        passphrase=passphrase,
    )
    suffix = " [encrypted]" if encrypt else ""
    print(f"created {box.task} ({box.agent}) at {box.events_path}{suffix}")
    return 0


def command_encrypt_box(args: argparse.Namespace) -> int:
    box = open_box(args, args.task)
    if args.command == "encrypt-box":
        result = box.encrypt_box(passphrase=resolve_passphrase(args, required=True))
        message = (
            f"encrypted {box.task}: {result['algo']} kdf={result.get('kdf', 'pbkdf2-hmac-sha256')}"
            if not args.json
            else result
        )
    else:
        result = box.decrypt_box()
        message = f"decrypted {box.task}" if not args.json else result
    if args.json:
        dump(result)
    else:
        print(message)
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
    elif args.command == "sensitive":
        result = box.sensitive(args.field, sensitive=not args.off)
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
        # P2-4 stateHash 延迟化：SDK 写路径 apply 响应缺省不带 stateHash
        # （内核跳过每写 canonical+sha256 全量重算，O(n²) 修复）——CLI 保持
        # 输出契约按需补取（单命令低频，显式 state_hash 一次 O(n)）。
        if "stateHash" not in result:
            result["stateHash"] = box.state_hash()
        dump(result)
    else:
        print(f"ok {result.get('stateHash') or box.state_hash()}")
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
    other = LoomBox.open(
        args.other,
        agent=args.agent,
        root=args.root,
        bridge=args.bridge,
        passphrase=resolve_passphrase(args),
    )
    result = box.merge(other)
    if args.json:
        dump(result)
    else:
        print(f"merged {args.task} with {args.other}: {result['stateHash']}")
    return 0


def command_path(args: argparse.Namespace) -> int:
    print(FileStore(args.root).events_path(args.task))


def command_sync_export(args: argparse.Namespace) -> int:
    """Phase 0 sync-git：bundle 导出（LOOMSYNC1 头+双锚+events JSONL）。"""
    box = open_box(args, args.task)
    events = box.export_events_jsonl(force_data=getattr(args, "force_data", False))
    lines = [line for line in events.splitlines() if line.strip()]
    tail_clock = 0
    if lines:
        try:
            tail_clock = int(json.loads(lines[-1]).get("clock", 0))
        except (json.JSONDecodeError, ValueError, TypeError):
            tail_clock = 0
    head = {
        "bundle": "LOOMSYNC1",
        "task": args.task,
        "fromMachine": socket.gethostname(),
        "clock": tail_clock,
        "count": len(lines),
    }
    body = json.dumps(head, ensure_ascii=False, separators=(",", ":")) + "\n" + "\n".join(lines)
    if not body.endswith("\n"):
        body += "\n"
    Path(args.out).write_text(body, encoding="utf-8")
    if os.environ.get("LOOMBOX_DEBUG"):
        print(f"DEBUG export: lines={len(lines)} clock={tail_clock} out={args.out}", file=sys.stderr)
    if not args.json:
        print(f"exported {args.task}: {len(lines)} events (clock={tail_clock}) -> {args.out}")
    else:
        dump(head)
    return 0


def command_sync_import(args: argparse.Namespace) -> int:
    """Phase 0 sync-git：bundle 导入（merge_events 按 id 去重幂等）。

    本地盒不存在时按 bundle task 建盒（新机器首导入）；本地盒存在则
    open 后走 SDK apply（data=bundle events 全量，重复导入无副作用）。"""
    bundle_path = Path(args.bundle)
    if not bundle_path.exists():
        print(f"loombox: bundle 不存在: {args.bundle}", file=sys.stderr)
        return 1
    lines = [
        line
        for line in bundle_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    if not lines:
        print("loombox: bundle 为空", file=sys.stderr)
        return 1
    head = json.loads(lines[0])
    if head.get("bundle") != "LOOMSYNC1":
        print("loombox: bundle 头非法（期望 LOOMSYNC1）", file=sys.stderr)
        return 1
    bundle_task = head.get("task", "")
    if not bundle_task:
        print("loombox: bundle 头缺 task", file=sys.stderr)
        return 1
    if args.task and args.task != bundle_task:
        print(
            f"loombox: bundle task={bundle_task} 与参数 task={args.task} 不一致",
            file=sys.stderr,
        )
        return 1
    # bundle events 是完整事件 JSONL（非 ops）。按 id 合并 bundle 与本地
    # 盘面行后整体落盘（幂等：同 id 保留先见行），再以合并后全量走 data
    # 通道（bridge load_box 幂等合并；ops 为空数组——纯导入无 appended）。
    events_lines = [line for line in lines[1:] if line.strip()]
    box_json = Path(args.root) / bundle_task / "box.json"
    if box_json.exists():
        box = open_box(args, bundle_task)
    else:
        box = LoomBox.create(
            bundle_task,
            agent=getattr(args, "agent", None) or "agent:planner",
            root=args.root,
            bridge=args.bridge,
            passphrase=resolve_passphrase(args),
        )
    ev_file = Path(args.root) / bundle_task / "events.jsonl"
    local_lines = (
        [line for line in ev_file.read_text(encoding="utf-8").splitlines() if line.strip()]
        if ev_file.exists()
        else []
    )

    def _ev_id(line: str) -> str:
        try:
            return json.loads(line).get("id", line)
        except json.JSONDecodeError:
            return line

    seen: dict[str, str] = {}
    for line in events_lines + local_lines:
        seen[_ev_id(line)] = line
    merged_lines = list(seen.values())
    ev_file.write_text("\n".join(merged_lines) + "\n", encoding="utf-8")
    events_data = "\n".join(merged_lines)
    payload = {
        "op": "apply",
        "taskId": bundle_task,
        "agentId": box.agent,
        "data": events_data,
        "protocolVersion": 2,
        "ops": [],
    }
    # force_data=True：合并后全量必须重传——cache-hit 省略 data 会让
    # bridge 端盒停在旧状态，其后的 authoritative writeback 会用旧盒
    # 覆盖刚合并的本地盘面（丢事件）。
    result = box.bridge.call(payload, force_data=True)
    if os.environ.get("LOOMBOX_DEBUG"):
        print(f"DEBUG import: merged_lines={len(merged_lines)} data_lines={len([l for l in events_data.splitlines() if l.strip()])} eventCount={result.get('eventCount')}", file=sys.stderr)
    if args.json:
        dump(result)
    else:
        event_count = result.get("eventCount", "")
        print(
            f"imported {len(events_lines)} events into {bundle_task}: "
            f"{result.get('stateHash') or box.state_hash()} (eventCount={event_count})"
        )
    return 0


def is_hub_url(hub: str) -> bool:
    """--hub 支持 http(s):// URL（Phase 2 轻服务 Hub）或本地目录（Phase 1）。"""
    return hub.startswith("http://") or hub.startswith("https://")


def hub_fetch_url(hub: str, task: str, since: str | None = None) -> str:
    """GET {hub}/{task}.bundle.jsonl（Phase 2 URL Hub）。"""
    import urllib.request

    url = f"{hub.rstrip('/')}/{task}.bundle.jsonl"
    if since:
        from urllib.parse import quote

        url += f"?since={quote(since, safe='')}"
    req = urllib.request.Request(url)
    token = os.environ.get("LOOMBOX_SYNC_TOKEN")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read().decode("utf-8")


def hub_put_url(hub: str, task: str, body: str) -> None:
    """PUT {hub}/{task}.bundle.jsonl（Phase 2 URL Hub）。"""
    import urllib.request

    url = f"{hub.rstrip('/')}/{task}.bundle.jsonl"
    req = urllib.request.Request(url, data=body.encode("utf-8"), method="PUT")
    token = os.environ.get("LOOMBOX_SYNC_TOKEN")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.status not in (200, 201):
            raise RuntimeError(f"hub put: {resp.status}")


def command_sync_push(args: argparse.Namespace) -> int:
    """Phase 1 静态 Hub / Phase 2 URL Hub：bundle 推送（{hub}/{task}.bundle.jsonl，
    最新覆盖——Hub 无状态信箱语义）。

    P1 增强：push 前先自动 pull+merge——离线场景本机新增的事件会先与
    Hub 的最新 bundle 合并进本地，再导出推送，消除「B push 覆盖 Hub 后
    A 的离线新变更在 Hub 缺失（丢失窗口=A 下次 push）」的并发覆盖风险。
    pull 的导入幂等（merge_events 按 id 去重），对已同步的盒无副作用。"""
    if is_hub_url(args.hub):
        # Phase 2 URL Hub：先 GET 合并（离线变更保全），再 PUT 推送
        box_json = Path(args.root) / args.task / "box.json"
        if box_json.exists():
            box = open_box(args, args.task)
        else:
            box = LoomBox.create(
                args.task,
                agent=getattr(args, "agent", None) or "agent:planner",
                root=args.root,
                bridge=args.bridge,
                passphrase=resolve_passphrase(args),
            )
        try:
            remote = hub_fetch_url(args.hub, args.task)
            lines = [line for line in remote.splitlines() if line.strip()]
            if lines and lines[0].startswith("{"):
                events = [json.loads(line) for line in lines[1:]]
                box.apply(events)
        except Exception as error:
            if "E_NO_BUNDLE" not in str(error):
                print(f"loombox: hub pull 失败（继续本地导出）: {error}", file=sys.stderr)
        events = box.export_events_jsonl(force_data=True)
        lines = [line for line in events.splitlines() if line.strip()]
        tail_clock = 0
        if lines:
            try:
                tail_clock = int(json.loads(lines[-1]).get("clock", 0))
            except (json.JSONDecodeError, ValueError, TypeError):
                tail_clock = 0
        head = {
            "bundle": "LOOMSYNC1",
            "task": args.task,
            "fromMachine": socket.gethostname(),
            "clock": tail_clock,
            "count": len(lines),
        }
        bundle_body = (
            json.dumps(head, ensure_ascii=False, separators=(",", ":"))
            + "\n"
            + "\n".join(lines)
        )
        try:
            hub_put_url(args.hub, args.task, bundle_body)
        except Exception as error:
            print(f"loombox: hub push 失败: {error}", file=sys.stderr)
            return 1
        if not args.json:
            n = len([l for l in events.splitlines() if l.strip()])
            print(f"pushed {args.task}: {n} events -> {args.hub}")
        return 0
    hub = Path(args.hub)
    hub.mkdir(parents=True, exist_ok=True)
    # 先 pull+merge：把 Hub 的最新状态合并进本地（离线变更保全）
    hub_bundle = hub / f"{args.task}.bundle.jsonl"
    if hub_bundle.exists():
        pull_args = argparse.Namespace(**vars(args))
        pull_args.bundle = str(hub_bundle)
        command_sync_import(pull_args)
    # 再导出推送（此时本地=本机+Hub 的合并态，bundle 完整）
    push_args = argparse.Namespace(**vars(args))
    push_args.out = str(hub_bundle)
    return command_sync_export(push_args)


def command_sync_pull(args: argparse.Namespace) -> int:
    """Phase 1 静态 Hub / Phase 2 URL Hub：从 Hub 拉 bundle 导入（幂等）。"""
    # daemon 长驻进程：外部写盘面后强制重传 data（stale 冻结防御）
    try:
        open_box(args, args.task).bridge.invalidate(args.task)
    except Exception:
        pass
    if is_hub_url(args.hub):
        box_json = Path(args.root) / args.task / "box.json"
        if not box_json.exists():
            # 首次拉取：本地盒不存在 → 需 task 明确（URL Hub 无头可预读，先建空盒）
            LoomBox.create(args.task, agent=getattr(args, "agent", None) or "agent:planner",
                           root=args.root, bridge=args.bridge,
                           passphrase=resolve_passphrase(args))
        remote = hub_fetch_url(args.hub, args.task)
        bundle_file = Path(args.root) / args.task / ".hub.bundle.jsonl"
        bundle_file.write_text(remote, encoding="utf-8")
        pull_args = argparse.Namespace(**vars(args))
        pull_args.bundle = str(bundle_file)
        return command_sync_import(pull_args)
    bundle = Path(args.hub) / f"{args.task}.bundle.jsonl"
    if not bundle.exists():
        print(f"loombox: Hub 中无 {args.task} 的 bundle: {bundle}", file=sys.stderr)
        return 1
    pull_args = argparse.Namespace(**vars(args))
    pull_args.bundle = str(bundle)
    return command_sync_import(pull_args)


def command_sync_watch(args: argparse.Namespace) -> int:
    """Phase 3 自动化秒级同步（轮询 daemon）——对全部 --hub 交替 pull+push。

    轮询形态（§1 非目标「非实时协同编辑」兼容：秒级延迟可接受；长连接/
    SSE 留后续评估）。--once 单轮模式（探针/CI）；--interval 控制轮询周期。
    peers 须显式可达地址（发现/NAT 穿透为部署级限制，不在本命令范围）。"""
    hubs = [h.strip() for h in args.hub.split(",") if h.strip()]
    if not hubs:
        print("loombox: --hub 为空", file=sys.stderr)
        return 1
    # 本地盒句柄：daemon 长驻进程的缓存失效入口（one_round 每轮 invalidate）。
    # 首次 watch 本地盒不存在 → 自动建盒（对齐 sync-import 新机器首导入）。
    if Path(args.root, args.task, "box.json").exists():
        box_local = open_box(args, args.task)
    else:
        box_local = LoomBox.create(
            args.task,
            agent=getattr(args, "agent", None) or "agent:planner",
            root=args.root,
            bridge=args.bridge,
            passphrase=resolve_passphrase(args),
        )
    box_bridge = box_local.bridge
    rounds_done = 0

    def one_round() -> None:
        nonlocal rounds_done
        rounds_done += 1
        # daemon 长驻进程：外部进程（其他机器/探针）更新盘面后，本进程的
        # bridge 缓存标记已失效——每轮强制 invalidate 强制重传全量 data，
        # 否则 bridge 端盒冻结在旧状态（stale 数据冻结）。
        box_bridge.invalidate(args.task)
        if os.environ.get("LOOMBOX_DEBUG"):
            print(f"DEBUG watch: invalidated {args.task} on daemon bridge, _data lines={len([l for l in box_local._data().splitlines() if l.strip()])}", file=sys.stderr)
        # 本地 SDK 盒缓存同步清理（events mtime 缓存由 mtime 检查自愈，无需手动）
        box_local._events_cache = None
        for hub in hubs:
            pull_args = argparse.Namespace(**vars(args))
            pull_args.hub = hub
            pull_args.force_data = True  # daemon 长驻进程：每轮强制重传 data
            try:
                command_sync_pull(pull_args)
            except LoomError as error:
                print(f"loombox: watch pull {hub} 失败: {error}", file=sys.stderr)
            push_args = argparse.Namespace(**vars(args))
            push_args.hub = hub
            push_args.force_data = True
            try:
                command_sync_push(push_args)
            except LoomError as error:
                print(f"loombox: watch push {hub} 失败: {error}", file=sys.stderr)
        if not args.json:
            print(f"watch round {rounds_done} done ({len(hubs)} hub)")

    if args.once:
        one_round()
        return 0
    if not args.json:
        print(f"watch: {len(hubs)} hub(s), interval={args.interval}s, Ctrl-C 退出")
    while True:
        one_round()
        time.sleep(args.interval)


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


def command_batch(args: argparse.Namespace) -> int:
    """批处理：一个进程内顺序执行多条子命令，复用同一常驻 bridge。

    输入为脚本文件（'-' 表示 stdin）：每行一条子命令，空行与 '#' 注释跳过。
    行内可带子命令自身参数（全局 flag 须置于子命令前，如 `--json why t f`）。
    默认 fail-fast（首条失败即停）；--keep-going 执行全部行并返回非零若有失败。
    --json 时每条命令输出一行紧凑 JSON 结果，文本输出并入 output 字段。
    """
    if args.file == "-":
        text = sys.stdin.read()
    else:
        text = Path(args.file).read_text(encoding="utf-8")

    statements: list[tuple[int, str]] = []
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        statements.append((lineno, line))
    if not statements:
        parser_error("batch input is empty")

    parser = build_parser()
    default_root_str = str(default_root())
    failures = 0
    for index, (lineno, line) in enumerate(statements):
        result: dict[str, object]
        try:
            out = io.StringIO()
            err = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                line_args = parser.parse_args(shlex.split(line))
                # 行内未显式指定 root 时继承 batch 全局值；bridge 复用常驻实例
                if line_args.root == default_root_str:
                    line_args.root = args.root
                line_args.bridge = args.bridge
                line_args.json = line_args.json or args.json
                ret = int(line_args.func(line_args))
            if ret != 0:
                raise LoomError(
                    "E_COMMAND_FAILED",
                    f"exit {ret}: {err.getvalue().strip() or out.getvalue().strip()}",
                )
            result = {"index": index, "line": lineno, "ok": True}
            if args.json:
                result["output"] = out.getvalue()
            else:
                sys.stdout.write(out.getvalue())
        except SystemExit:
            # argparse 语法错误（usage 已被重定向捕获；此处精简为一行）
            failures += 1
            result = {
                "index": index,
                "line": lineno,
                "ok": False,
                "code": "E_INVALID_ARGUMENT",
                "message": f"invalid command: {line}",
            }
            if not args.json:
                print(f"loombox batch: line {lineno}: {result['message']}", file=sys.stderr)
        except LoomError as error:
            failures += 1
            result = {
                "index": index,
                "line": lineno,
                "ok": False,
                "code": error.code,
                "message": error.message,
            }
            if not args.json:
                print(f"loombox batch: line {lineno}: {error}", file=sys.stderr)
        if args.json:
            print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
        if failures and not args.keep_going:
            return 1
    return 1 if failures else 0


def parser_error(message: str) -> None:
    print(f"loombox: {message}", file=sys.stderr)
    raise SystemExit(2)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="loombox", description="LoomDB filesystem CLI")
    parser.add_argument("--root", default=str(default_root()), help="memory root (default .loombox)")
    parser.add_argument("--bridge", default=None, help="native bridge executable")
    parser.add_argument("--json", action="store_true", help="emit machine-readable JSON")
    parser.add_argument(
        "--key",
        default=None,
        help="encryption passphrase (falls back to LOOMBOX_KEY; encrypted boxes only)",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    create = sub.add_parser("create")
    create.add_argument("task")
    create.add_argument("--agent", default="agent:planner")
    create.add_argument(
        "--encrypt",
        action="store_true",
        help="create an encrypted box (key from --key/LOOMBOX_KEY/prompt)",
    )
    create.set_defaults(func=command_create)

    for name, help_text in (
        ("encrypt-box", "convert a plaintext box to an encrypted box in place"),
        ("decrypt-box", "convert an encrypted box to a plaintext box in place"),
    ):
        command = sub.add_parser(name, help=help_text)
        command.add_argument("task")
        command.add_argument("--agent", default=None)
        command.set_defaults(func=command_encrypt_box)

    list_cmd = sub.add_parser("list")
    list_cmd.set_defaults(func=command_list)

    for name in ("set", "fact", "observe", "decide", "artifact", "policy", "permission", "sensitive"):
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
        elif name == "sensitive":
            command.add_argument("field")
            command.add_argument(
                "--off", action="store_true", help="取消敏感标记（默认标记）"
            )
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

    sync_export = sub.add_parser(
        "sync-export", help="Phase 0 sync-git: export bundle (LOOMSYNC1 head + events JSONL)"
    )
    sync_export.add_argument("task")
    sync_export.add_argument("--out", required=True, help="bundle 输出文件路径")
    sync_export.add_argument("--agent", default=None)
    sync_export.set_defaults(func=command_sync_export)

    sync_import = sub.add_parser(
        "sync-import", help="Phase 0 sync-git: import bundle（幂等，按 id 去重）"
    )
    sync_import.add_argument("task", nargs="?", default=None, help="可选，缺省用 bundle 头 task")
    sync_import.add_argument("--bundle", required=True, help="bundle 输入文件路径")
    sync_import.add_argument("--agent", default=None)
    sync_import.set_defaults(func=command_sync_import)

    sync_push = sub.add_parser(
        "sync-push", help="Phase 1 静态 Hub：推送 bundle 到 Hub 目录（最新覆盖）"
    )
    sync_push.add_argument("task")
    sync_push.add_argument("--hub", required=True, help="Hub 目录（对象存储模拟）")
    sync_push.set_defaults(func=command_sync_push)

    sync_pull = sub.add_parser(
        "sync-pull", help="Phase 1 静态 Hub：从 Hub 目录拉取导入（幂等）"
    )
    sync_pull.add_argument("task")
    sync_pull.add_argument("--hub", required=True)
    sync_pull.set_defaults(func=command_sync_pull)

    sync_watch = sub.add_parser(
        "sync-watch", help="Phase 3 自动化秒级同步：对全部 --hub 轮询 pull+push"
    )
    sync_watch.add_argument("task")
    sync_watch.add_argument(
        "--hub", required=True,
        help="Hub（目录或 http(s):// URL），多个以逗号分隔",
    )
    sync_watch.add_argument("--interval", type=float, default=2.0, help="轮询周期秒数")
    sync_watch.add_argument("--once", action="store_true", help="单轮同步后退出")
    sync_watch.add_argument("--agent", default=None)
    sync_watch.set_defaults(func=command_sync_watch)

    batch = sub.add_parser("batch", help="run multiple subcommands in one process")
    batch.add_argument("file", help="script file with one subcommand per line ('-' for stdin)")
    batch.add_argument(
        "--keep-going", action="store_true", help="run all lines even after a failure"
    )
    batch.set_defaults(func=command_batch)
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