#!/usr/bin/env node
// MCP Server 协议级回归测试：node --test platform/mcp/server_test.mjs
// 覆盖：initialize 握手、tools/list 枚举、tools/call 全流程（真实 CLI+bridge 后端）、
//       错误路径（未知工具/未知方法/不存在 task）、健壮性（非法 JSON 行不崩）。
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { existsSync } from "node:fs";
import { join, resolve } from "node:path";
import readline from "node:readline";
import { after, before, test } from "node:test";
import { PersistentBridge } from "./bridge.mjs";

const REPO = resolve(import.meta.dirname, "..", "..");
const SERVER = join(REPO, "platform", "mcp", "server.mjs");
const CLI = join(REPO, "platform", "cli", "loombox.py");

const EXPECTED_TOOLS = [
  "loombox_context",
  "loombox_next",
  "loombox_why",
  "loombox_check",
  "loombox_list",
  "loombox_retract_fact",
  "loombox_retract_observation",
  "loombox_retract_artifact",
  "loombox_retract_decision",
  "loombox_clear_field",
  "loombox_search",
  "loombox_merge",
  "loombox_audit",
  "loombox_subscribe",
];

// moon clean 只清 _build 不清 dist：半缺失时回退 dist 产物（同一构建输出）。
const BRIDGE_BUILD = join(
  REPO,
  "_build",
  "native",
  "release",
  "build",
  "cmd",
  "bridge",
  "bridge.exe",
);
const BRIDGE_DIST = join(REPO, "dist", "loombox-bridge");
const BRIDGE = existsSync(BRIDGE_BUILD) ? BRIDGE_BUILD : BRIDGE_DIST;

if (!existsSync(BRIDGE)) {
  throw new Error(
    `bridge missing: ${BRIDGE_BUILD} / ${BRIDGE_DIST}; run scripts/build_bridge.sh first`,
  );
}

function cli(root, ...args) {
  const proc = spawnSync("python3", [CLI, "--root", root, ...args], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (proc.status !== 0) {
    throw new Error(`cli ${args.join(" ")} exited ${proc.status}: ${proc.stderr}`);
  }
  return proc.stdout;
}

function startServer(root) {
  const proc = spawn(process.execPath, [SERVER], {
    env: { ...process.env, LOOMBOX_ROOT: root, PYTHON: "python3" },
    stdio: ["pipe", "pipe", "pipe"],
  });
  const rl = readline.createInterface({ input: proc.stdout });
  const pending = new Map();
  const stderrChunks = [];
  let nextId = 1;
  rl.on("line", (line) => {
    if (!line.trim()) return;
    const msg = JSON.parse(line);
    const settle = pending.get(msg.id);
    if (settle) {
      pending.delete(msg.id);
      settle(msg);
    }
  });
  proc.stderr.on("data", (chunk) => stderrChunks.push(String(chunk)));
  const server = {
    proc,
    stderr: () => stderrChunks.join(""),
    request(method, params) {
      const id = nextId++;
      const payload = { jsonrpc: "2.0", id, method };
      if (params !== undefined) payload.params = params;
      return new Promise((resolveRequest) => {
        pending.set(id, resolveRequest);
        proc.stdin.write(`${JSON.stringify(payload)}\n`);
      });
    },
    notify(method, params) {
      const payload = { jsonrpc: "2.0", method };
      if (params !== undefined) payload.params = params;
      proc.stdin.write(`${JSON.stringify(payload)}\n`);
    },
    sendRaw(text) {
      proc.stdin.write(`${text}\n`);
    },
    close() {
      return new Promise((resolveClose) => {
        proc.stdin.end();
        proc.on("exit", () => resolveClose());
      });
    },
  };
  return server;
}

let root;
let server;
let task;

before(async () => {
  root = mkdtempSync(join(tmpdir(), "loombox-mcp-"));
  server = startServer(root);
  // 用 CLI 预置一个盒：MCP 工具面不含 create；写读全流程经 CLI 建底再由 MCP 验证
  task = "mcp-issue-7";
  cli(root, "create", task, "--agent", "agent:reviewer");
  cli(root, "set", task, "status", "in_progress");
  cli(root, "fact", task, "repo", "buildTool", "pnpm", "--source", "tool:scanner");
  cli(root, "observe", task, "pnpm test", "pass", "all green");
});

after(async () => {
  await server.close();
  rmSync(root, { recursive: true, force: true });
});

test("initialize handshake echoes protocolVersion and exposes tools capability", async () => {
  const response = await server.request("initialize", { protocolVersion: "2025-06-18" });
  assert.equal(response.jsonrpc, "2.0");
  assert.ok(Number.isInteger(response.id));
  assert.equal(response.result.protocolVersion, "2025-06-18");
  assert.deepEqual(response.result.capabilities, { tools: {} });
  assert.equal(response.result.serverInfo.name, "loombox");
  assert.ok(response.result.serverInfo.version);
});

test("notifications/initialized produces no response and keeps server alive", async () => {
  server.notify("notifications/initialized");
  const probe = await server.request("tools/list");
  assert.ok(probe.result.tools.length > 0);
});

test("tools/list returns exactly the expected tool set with schemas", async () => {
  const response = await server.request("tools/list");
  const names = response.result.tools.map((tool) => tool.name).sort();
  assert.deepEqual(names, [...EXPECTED_TOOLS].sort());
  for (const tool of response.result.tools) {
    assert.ok(tool.description, `${tool.name} needs a description`);
    assert.equal(tool.inputSchema.type, "object");
  }
  const schemaOf = Object.fromEntries(
    response.result.tools.map((tool) => [tool.name, tool.inputSchema]),
  );
  assert.deepEqual(schemaOf.loombox_context.required, ["task"]);
  assert.deepEqual(schemaOf.loombox_retract_fact.required, ["task", "subject", "predicate"]);
  assert.deepEqual(schemaOf.loombox_clear_field.required, ["task", "field"]);
});

test("loombox_list sees the CLI-created box", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_list",
    arguments: {},
  });
  assert.equal(response.result.isError, false);
  const boxes = JSON.parse(response.result.content[0].text);
  const names = boxes.map((box) => box.task);
  assert.ok(names.includes(task), `expected ${task} in ${names}`);
});

test("loombox_context returns machine-readable pack for the task", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_context",
    arguments: { task, agent: "agent:reviewer" },
  });
  assert.equal(response.result.isError, false);
  const context = JSON.parse(response.result.content[0].text);
  assert.equal(context.status, "in_progress");
  assert.equal(context.facts[0].object, "pnpm");
  assert.equal(context.observations[0].status, "pass");
});

test("loombox_next returns executable actions once a blocker exists", async () => {
  // Box::next 仅在 blocked（等）状态派生动作（query.mbt:1250-1268）；
  // in_progress 且无 plan/decision 时返回空数组是正确行为。
  cli(root, "set", task, "status", "blocked");
  const response = await server.request("tools/call", {
    name: "loombox_next",
    arguments: { task, agent: "agent:reviewer" },
  });
  assert.equal(response.result.isError, false);
  const actions = JSON.parse(response.result.content[0].text);
  assert.ok(Array.isArray(actions));
  assert.ok(actions.length >= 1, `expected derived actions, got ${JSON.stringify(actions)}`);
  cli(root, "set", task, "status", "in_progress");
});

test("loombox_why explains the current value with a source chain", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_why",
    arguments: { task, field: "status" },
  });
  assert.equal(response.result.isError, false);
  const why = JSON.parse(response.result.content[0].text);
  assert.ok(Array.isArray(why.chain));
  assert.ok(why.chain.length >= 1);
});

test("loombox_check reports health line", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_check",
    arguments: { task },
  });
  assert.equal(response.result.isError, false);
  assert.match(response.result.content[0].text, /contradictions=\d+/);
});

test("loombox_clear_field writes through CLI and context reflects removal", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_clear_field",
    arguments: { task, field: "status" },
  });
  assert.equal(response.result.isError, false);
  const context = JSON.parse(
    (await server.request("tools/call", {
      name: "loombox_context",
      arguments: { task },
    })).result.content[0].text,
  );
  assert.equal(context.status, "open"); // LoomDB 约定：status 缺失时展示默认值 open
  cli(root, "set", task, "status", "in_progress");
});

test("loombox_retract_fact removes the fact", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_retract_fact",
    arguments: { task, subject: "repo", predicate: "buildTool" },
  });
  assert.equal(response.result.isError, false);
  const context = JSON.parse(
    (await server.request("tools/call", {
      name: "loombox_context",
      arguments: { task },
    })).result.content[0].text,
  );
  assert.equal(context.facts.length, 0);
  cli(root, "fact", task, "repo", "buildTool", "pnpm", "--source", "tool:scanner");
});

test("unknown tool reports isError with reason", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_nonexistent",
    arguments: {},
  });
  assert.equal(response.result.isError, true);
  assert.match(response.result.content[0].text, /unknown tool/);
});

test("unknown method answers JSON-RPC error -32601", async () => {
  const response = await server.request("resources/list");
  assert.equal(response.error.code, -32601);
  assert.match(response.error.message, /method not found/);
});

test("tools/call on missing task reports isError instead of crashing", async () => {
  const response = await server.request("tools/call", {
    name: "loombox_context",
    arguments: { task: "no-such-task" },
  });
  assert.equal(response.result.isError, true);
  assert.match(response.result.content[0].text, /E_TASK_NOT_FOUND/);
});

test("invalid JSON line is ignored and server keeps serving", async () => {
  server.sendRaw("{this is not json");
  server.sendRaw("");
  const response = await server.request("tools/list");
  assert.ok(Array.isArray(response.result.tools));
});

// ── A2：常驻 bridge 化专项 ─────────────────────────────────────

test("PersistentBridge prepares v2 payloads and omits data on cache hit", () => {
  const pb = new PersistentBridge(BRIDGE);
  const [firstRequest, firstSegments] = pb._prepareRequest({
    op: "context",
    taskId: "t",
    data: "EV\n",
  });
  assert.equal(JSON.parse(firstRequest).protocolVersion, 2);
  assert.equal(JSON.parse(firstRequest).data, "@@stdin");
  assert.deepEqual(firstSegments, ["EV\n"]);
  pb._updateCacheState("t", { cacheHit: true }); // P2-1：cacheHit 判定契约（LRU/TTL 逐出配套）
  const [hitRequest, hitSegments] = pb._prepareRequest({
    op: "context",
    taskId: "t",
    data: "EV\n",
  });
  assert.equal(JSON.parse(hitRequest).data, undefined); // cache 命中省略 data
  assert.deepEqual(hitSegments, []);
  const [missRequest, missSegments] = pb._prepareRequest({
    op: "context",
    taskId: "other",
    data: "X\n",
  });
  assert.equal(JSON.parse(missRequest).data, "@@stdin"); // 其它 task 仍传
  assert.deepEqual(missSegments, ["X\n"]);
  const [reloadRequest, reloadSegments] = pb._prepareRequest({
    op: "context",
    taskId: "t",
    data: "EV\n",
    reload: true,
  });
  assert.equal(JSON.parse(reloadRequest).data, "@@stdin"); // reload 强制传（外部写感知）
  assert.deepEqual(reloadSegments, ["EV\n"]);
  pb.close();
});

test("PersistentBridge survives bridge process death", async () => {
  const pb = new PersistentBridge(BRIDGE);
  const first = await pb.call({
    op: "state_hash",
    taskId: "probe-survive",
    agentId: "agent:x",
    data: "",
  });
  assert.equal(first.ok, true);
  process.kill(pb.proc.pid, "SIGKILL"); // 模拟崩溃
  await new Promise((resolveDelay) => setTimeout(resolveDelay, 50));
  const second = await pb.call({
    op: "state_hash",
    taskId: "probe-survive",
    agentId: "agent:x",
    data: "",
  });
  assert.equal(second.ok, true); // respawn（或降级 one-shot）后恢复
  pb.usePersistent = false; // one-shot 降级路径覆盖
  const third = await pb.call({
    op: "state_hash",
    taskId: "probe-survive",
    agentId: "agent:x",
    data: "",
  });
  assert.equal(third.ok, true);
  pb.close();
});

test("MCP server recovers when its bridge child is killed", async () => {
  // 经 /proc 找 server 的 bridge 子进程（ppid=server.pid 且 cmdline 含
  // bridge.exe（_build）或 loombox-bridge（dist 回退））
  const bridgePid = () => {
    for (const entry of readdirSync("/proc")) {
      if (!/^\d+$/.test(entry)) continue;
      try {
        const cmdline = readFileSync(`/proc/${entry}/cmdline`, "utf8");
        if (!cmdline.includes("bridge.exe") && !cmdline.includes("loombox-bridge")) {
          continue;
        }
        const stat = readFileSync(`/proc/${entry}/stat`, "utf8");
        if (Number(stat.split(") ")[1].split(" ")[1]) === server.proc.pid) {
          return Number(entry);
        }
      } catch {}
    }
    return null;
  };
  const warmup = await server.request("tools/call", {
    name: "loombox_check",
    arguments: { task },
  });
  assert.equal(warmup.result.isError, false);
  const pid = bridgePid();
  assert.ok(pid, "bridge child not found");
  process.kill(pid, "SIGKILL");
  await new Promise((resolveDelay) => setTimeout(resolveDelay, 50));
  const response = await server.request("tools/call", {
    name: "loombox_context",
    arguments: { task },
  });
  assert.equal(
    response.result.isError,
    false,
    `recovery failed: ${response.result.content[0].text}`,
  );
  assert.equal(JSON.parse(response.result.content[0].text).status, "in_progress");
});

test("MCP context loads >128KB history via stdin segment", async () => {
  // Python SDK（stdin 段）一次进程写 30×5KB 事件历史（>128KB）
  const bigTask = "mcp-bigdata-1";
  const script = [
    "import sys, json",
    `sys.path.insert(0, ${JSON.stringify(join(REPO, "platform", "sdk", "python"))})`,
    "from loomdb import LoomBox",
    `box = LoomBox.create(${JSON.stringify(bigTask)}, agent="agent:reviewer", root=${JSON.stringify(root)})`,
    "for i in range(30):",
    '    box.fact("data", f"key{i:03d}", "v" * 5000, source="tool:bulk")',
    "print(json.dumps({'hash': box.state_hash()}))",
  ].join("\n");
  const proc = spawnSync("python3", ["-c", script], {
    encoding: "utf8",
    maxBuffer: 8 * 1024 * 1024,
  });
  assert.equal(proc.status, 0, proc.stderr);
  const response = await server.request("tools/call", {
    name: "loombox_context",
    arguments: { task: bigTask },
  });
  assert.equal(
    response.result.isError,
    false,
    response.result.content[0].text,
  );
  const context = JSON.parse(response.result.content[0].text);
  assert.equal(context.facts.length, 30);
  // 第二次：BoxCache 命中省略 data 传输，同样正确
  const again = await server.request("tools/call", {
    name: "loombox_context",
    arguments: { task: bigTask },
  });
  assert.equal(JSON.parse(again.result.content[0].text).facts.length, 30);
});
