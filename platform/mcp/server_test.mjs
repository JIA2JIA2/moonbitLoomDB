#!/usr/bin/env node
// MCP Server 协议级回归测试：node --test platform/mcp/server_test.mjs
// 覆盖：initialize 握手、tools/list 枚举、tools/call 全流程（真实 CLI+bridge 后端）、
//       错误路径（未知工具/未知方法/不存在 task）、健壮性（非法 JSON 行不崩）。
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { existsSync } from "node:fs";
import { join, resolve } from "node:path";
import readline from "node:readline";
import { after, before, test } from "node:test";

const REPO = resolve(import.meta.dirname, "..", "..");
const SERVER = join(REPO, "platform", "mcp", "server.mjs");
const CLI = join(REPO, "platform", "cli", "loombox.py");
const BRIDGE =
  join(REPO, "_build", "native", "release", "build", "cmd", "bridge", "bridge.exe");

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
];

if (!existsSync(BRIDGE)) {
  throw new Error(`bridge missing: ${BRIDGE}; run scripts/build_bridge.sh first`);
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
