#!/usr/bin/env node
// MCP Server：常驻 Node 进程直连常驻 bridge（platform/mcp/bridge.mjs），
// 落盘职责（apply 增量追加 / 快照保存 / 陈旧快照清理）对照 Python SDK 语义。
// 旧实现每个 tools/call spawnSync 一次 Python CLI（~30-50ms/次）；改造后
// 复用 bridge BoxCache：同 task 第二次起省略 data 传输，工具调用 ~2-5ms。
import { createInterface } from "node:readline";
import {
  closeSync,
  existsSync,
  appendFileSync,
  openSync,
  readFileSync,
  readSync,
  readdirSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { join, resolve } from "node:path";
import { LoomError, PersistentBridge } from "./bridge.mjs";

const TOOLS = [
  {
    name: "loombox_context",
    description: "Read a LoomDB context pack for a task and agent.",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string" },
        agent: { type: "string" },
        view: { type: "string" },
        asOf: { type: "string" },
        root: { type: "string" },
      },
      required: ["task"],
    },
  },
  {
    name: "loombox_next",
    description: "Return executable next actions for a task.",
    inputSchema: {
      type: "object",
      properties: { task: { type: "string" }, agent: { type: "string" }, root: { type: "string" } },
      required: ["task"],
    },
  },
  {
    name: "loombox_why",
    description: "Explain why a field has its current value.",
    inputSchema: {
      type: "object",
      properties: { task: { type: "string" }, field: { type: "string" }, root: { type: "string" } },
      required: ["task", "field"],
    },
  },
  {
    name: "loombox_check",
    description: "Check memory health (contradictions and stale decisions).",
    inputSchema: {
      type: "object",
      properties: { task: { type: "string" }, root: { type: "string" } },
      required: ["task"],
    },
  },
  {
    name: "loombox_list",
    description: "List known memory boxes.",
    inputSchema: { type: "object", properties: { root: { type: "string" } } },
  },
  {
    name: "loombox_retract_fact",
    description: "Retract a fact from a task box.",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string" },
        subject: { type: "string" },
        predicate: { type: "string" },
        root: { type: "string" },
      },
      required: ["task", "subject", "predicate"],
    },
  },
  {
    name: "loombox_retract_observation",
    description: "Retract an observation from a task box.",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string" },
        id: { type: "string" },
        root: { type: "string" },
      },
      required: ["task", "id"],
    },
  },
  {
    name: "loombox_retract_artifact",
    description: "Retract an artifact from a task box.",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string" },
        id: { type: "string" },
        root: { type: "string" },
      },
      required: ["task", "id"],
    },
  },
  {
    name: "loombox_retract_decision",
    description: "Retract a decision from a task box.",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string" },
        id: { type: "string" },
        root: { type: "string" },
      },
      required: ["task", "id"],
    },
  },
  {
    name: "loombox_clear_field",
    description: "Clear a task field from a task box.",
    inputSchema: {
      type: "object",
      properties: {
        task: { type: "string" },
        field: { type: "string" },
        root: { type: "string" },
      },
      required: ["task", "field"],
    },
  },
];

// ── 精简文件存储（对照 FileStore 语义）─────────────────────────

function resolveRoot(argsRoot) {
  return resolve(String(argsRoot || process.env.LOOMBOX_ROOT || ".loombox"));
}

function taskDir(root, task) {
  if (!task || task === "." || task === "..") {
    throw new LoomError("E_INVALID_ARGUMENT", `invalid task name: ${task}`);
  }
  return join(root, encodeURIComponent(task));
}

function readBoxAgent(root, task) {
  const metaPath = join(taskDir(root, task), "box.json");
  if (!existsSync(metaPath)) throw new LoomError("E_TASK_NOT_FOUND", task);
  return JSON.parse(readFileSync(metaPath, "utf8")).agent || "agent:planner";
}

// 对照 _data()：优先完整快照（含 base），回退事件 JSONL。
// P0-c/d 落后检测：快照时钟（LOOMDB1 clock| 行 / 加密容器 JSON 头 clock
// 字段）落后于事件日志尾行时钟（v4 节流窗口/外部写）→ 回退 events 全量，
// 宁可慢不可丢事件。
function snapshotClockOf(snapshotPath) {
  const fd = openSync(snapshotPath, "r");
  const head = Buffer.alloc(256);
  const bytesRead = readSync(fd, head, 0, 256, 0);
  closeSync(fd);
  const lines = head.toString("utf8", 0, bytesRead).split("\n");
  if (lines[0].startsWith("LOOMBOX-ENC1 ")) {
    const meta = JSON.parse(lines[0].slice("LOOMBOX-ENC1 ".length));
    const value = Number(meta.clock ?? -1);
    return value >= 0 ? value : null;
  }
  let idx = 2; // LOOMDB1=0、task=1，从 template/clock 行起
  while (idx < lines.length && lines[idx].startsWith("template|")) idx += 1;
  const clockLine = lines[idx];
  if (clockLine && clockLine.startsWith("clock|")) {
    const value = Number.parseInt(clockLine.slice(6), 10);
    return Number.isFinite(value) ? value : null;
  }
  return null;
}

function eventsTailClockOf(eventsPath, size) {
  // P1 教训：大事件（单条 JSON 行可 >10KB）下尾 8KB 可能整段落在
  // object 值内部 → 提取 None。加大到 64KB 覆盖多个完整事件行。
  const start = Math.max(0, size - 65536);
  const fd = openSync(eventsPath, "r");
  const buf = Buffer.alloc(size - start);
  readSync(fd, buf, 0, size - start, start);
  closeSync(fd);
  const lines = buf
    .toString("utf8")
    .split(/\r?\n/)
    .filter((line) => line.trim());
  if (!lines.length) return 0;
  const idx = lines[lines.length - 1].indexOf('"clock":');
  if (idx < 0) return null;
  const start2 = idx + 8;
  let end = start2;
  while (end < lines[lines.length - 1].length &&
    lines[lines.length - 1][end] >= "0" &&
    lines[lines.length - 1][end] <= "9") end += 1;
  if (end === start2) return null;
  const value = Number.parseInt(lines[lines.length - 1].slice(start2, end), 10);
  return Number.isFinite(value) ? value : null;
}

function dataPath(root, task) {
  const snapshotPath = join(taskDir(root, task), "box.snapshot");
  const eventsPath = join(taskDir(root, task), "events.jsonl");
  if (!existsSync(snapshotPath)) {
    if (!existsSync(eventsPath)) throw new LoomError("E_TASK_NOT_FOUND", task);
    return eventsPath;
  }
  const snapClock = snapshotClockOf(snapshotPath);
  const evClock = eventsTailClockOf(eventsPath, statSync(eventsPath).size);
  if (snapClock !== null && evClock !== null && evClock <= snapClock) {
    return snapshotPath;
  }
  // 落后/不可判定 → events 全量（慢但正确）
  return eventsPath;
}

// ── 外部写感知（磁盘指纹）──────────────────────────────────────
// bridge BoxCache 按内存 box 服务请求；CLI 等外部进程写盘后缓存会读到
// 陈旧状态，且 apply 追加会产生同 id 不同内容的脏行。指纹检测：外部改
// → 请求带 reload=true 强制 bridge 从最新 data 重建；自身写盘后主动
// 刷新指纹，不误触发重建。
const diskFingerprints = new Map(); // task -> `${path}:${size}:${mtimeMs}`

function fingerprint(root, task) {
  const path = dataPath(root, task);
  const stat = statSync(path);
  return `${path}:${stat.size}:${stat.mtimeMs}`;
}

function readDataForRequest(root, task) {
  const current = fingerprint(root, task);
  const previous = diskFingerprints.get(task);
  diskFingerprints.set(task, current);
  return { data: readFileSync(dataPath(root, task), "utf8"), changed: current !== previous };
}

function updateFingerprint(root, task) {
  try {
    diskFingerprints.set(task, fingerprint(root, task));
  } catch {
    diskFingerprints.delete(task);
  }
}

function readData(root, task) {
  return readFileSync(dataPath(root, task), "utf8");
}

function appendEvents(root, task, appended) {
  if (appended) {
    appendFileSync(join(taskDir(root, task), "events.jsonl"), appended, "utf8");
  }
}

function saveEventsAll(root, task, events) {
  writeFileSync(join(taskDir(root, task), "events.jsonl"), events, "utf8");
}

// 对照 Python save_snapshot：bridge 省略 snapshot = 无 compact 基座，
// 删除可能陈旧的旧文件，避免下次 _data() 误用过期快照
function saveSnapshotFile(root, task, snapshot) {
  const path = join(taskDir(root, task), "box.snapshot");
  if (snapshot === undefined || snapshot === null) {
    try {
      unlinkSync(path);
    } catch {}
    return;
  }
  writeFileSync(path, snapshot, "utf8");
}

function listBoxes(root) {
  if (!existsSync(root)) return [];
  return readdirSync(root, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .filter((entry) => existsSync(join(root, entry.name, "box.json")))
    .map((entry) => JSON.parse(readFileSync(join(root, entry.name, "box.json"), "utf8")))
    .sort((a, b) => a.task.localeCompare(b.task));
}

// ── 工具执行（直连常驻 bridge）────────────────────────────────

let bridge = null;

function getBridge() {
  if (!bridge) bridge = new PersistentBridge();
  return bridge;
}

function dump(value) {
  return JSON.stringify(value, null, 2);
}

function okText(text) {
  return { isError: false, content: [{ type: "text", text }] };
}

const WRITE_OPS = {
  loombox_retract_fact: (args) => ({
    op: "retract_fact",
    subject: args.subject,
    predicate: args.predicate,
  }),
  loombox_retract_observation: (args) => ({
    op: "retract_observation",
    observationId: args.id,
  }),
  loombox_retract_artifact: (args) => ({ op: "retract_artifact", artifactId: args.id }),
  loombox_retract_decision: (args) => ({ op: "retract_decision", decisionId: args.id }),
  loombox_clear_field: (args) => ({ op: "clear_task_field", field: args.field }),
};

async function callTool(name, args = {}) {
  const root = resolveRoot(args.root);
  try {
    const client = getBridge();
    if (name === "loombox_context") {
      const agentId = args.agent || readBoxAgent(root, args.task);
      const { data, changed } = readDataForRequest(root, args.task);
      const payload = {
        op: "context",
        taskId: args.task,
        agentId,
        data,
        ...(changed ? { reload: true } : {}),
      };
      if (args.view) payload.view = args.view;
      if (args.asOf) payload.asOf = args.asOf;
      if (args.sort) payload.sort = args.sort;
      const result = await client.call(payload);
      return okText(dump(result.context));
    }
    if (name === "loombox_next") {
      const agentId = args.agent || readBoxAgent(root, args.task);
      const { data, changed } = readDataForRequest(root, args.task);
      const result = await client.call({
        op: "next",
        taskId: args.task,
        agentId,
        data,
        ...(changed ? { reload: true } : {}),
      });
      return okText(dump(result.actions));
    }
    if (name === "loombox_why") {
      const { data, changed } = readDataForRequest(root, args.task);
      const result = await client.call({
        op: "why",
        taskId: args.task,
        agentId: readBoxAgent(root, args.task),
        data,
        ...(changed ? { reload: true } : {}),
        field: args.field,
      });
      return okText(dump(result.why));
    }
    if (name === "loombox_check") {
      const { data, changed } = readDataForRequest(root, args.task);
      const result = await client.call({
        op: "health",
        taskId: args.task,
        agentId: readBoxAgent(root, args.task),
        data,
        ...(changed ? { reload: true } : {}),
      });
      // 输出格式与 CLI print_check 一致（MCP 回归契约）
      const health = result.health;
      const contradictions = Number(health.contradictions || 0);
      const staleDecisions = Number(health.staleDecisions || 0);
      const unlinkedObservations = Number(health.unlinkedObservations || 0);
      const status = contradictions === 0 && staleDecisions === 0 ? "ok" : "FAIL";
      return okText(
        `${args.task}: ${status} contradictions=${contradictions} ` +
          `staleDecisions=${staleDecisions} unlinkedObservations=${unlinkedObservations}`,
      );
    }
    if (name === "loombox_list") {
      return okText(dump(listBoxes(root)));
    }
    const writeOp = WRITE_OPS[name];
    if (writeOp) {
      const agentId = readBoxAgent(root, args.task);
      // 写路径同样走外部写感知：cache 命中省略 data 仅在磁盘未被外部修改时安全
      const { data, changed } = readDataForRequest(root, args.task);
      const result = await client.call({
        op: "apply",
        taskId: args.task,
        agentId,
        data,
        ...(changed ? { reload: true } : {}),
        ops: [writeOp(args)],
      });
      const appended = result.appendedEvents;
      if (appended !== undefined && appended !== null) {
        // 协议 v2：仅新增事件 → 追加写盘 O(增量)
        appendEvents(root, args.task, appended);
      } else {
        // 旧 bridge 降级：全量覆盖
        saveEventsAll(root, args.task, result.events);
      }
      saveSnapshotFile(root, args.task, result.snapshot);
      updateFingerprint(root, args.task); // 自身写盘：刷新指纹，不误触发下次重建
      return okText(`ok ${result.stateHash}`);
    }
    return { isError: true, content: [{ type: "text", text: `unknown tool ${name}` }] };
  } catch (error) {
    const text =
      error instanceof LoomError ? error.message : String(error.message || error);
    return { isError: true, content: [{ type: "text", text }] };
  }
}

const reader = createInterface({ input: process.stdin });
reader.on("line", (line) => {
  if (!line.trim()) return;
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    return;
  }
  const send = (result) =>
    process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id: request.id, result })}\n`);
  if (request.method === "initialize") {
    send({
      protocolVersion: request.params?.protocolVersion || "2024-11-05",
      capabilities: { tools: {} },
      serverInfo: { name: "loombox", version: "0.3.0" },
    });
  } else if (request.method === "notifications/initialized") {
    return;
  } else if (request.method === "tools/list") {
    send({ tools: TOOLS });
  } else if (request.method === "tools/call") {
    callTool(request.params?.name, request.params?.arguments).then(send);
  } else {
    process.stdout.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: request.id ?? null,
        error: { code: -32601, message: "method not found" },
      })}\n`,
    );
  }
});

process.on("exit", () => {
  try {
    if (bridge) bridge.close();
  } catch {}
});

// bridge 对 stdin EOF 不退出且 ChildProcess 是 active handle：
// stdin 关闭（客户端断开/测试结束）时必须显式关 bridge 并退出进程
reader.on("close", () => {
  if (!bridge) process.exit(0);
  bridge.close(() => process.exit(0));
});
