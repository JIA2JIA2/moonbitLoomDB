#!/usr/bin/env node
import { createInterface } from "node:readline";
import { spawnSync } from "node:child_process";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repo = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
const cli = join(repo, "platform", "cli", "loombox.py");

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

function run(args) {
  const proc = spawnSync(process.env.PYTHON || "python3", [cli, ...args], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  return { code: proc.status ?? 0, stdout: proc.stdout || "", stderr: proc.stderr || "" };
}

function callTool(name, args = {}) {
  const root = args.root || process.env.LOOMBOX_ROOT || ".loombox";
  let result;
  if (name === "loombox_context") {
    const command = [cli, "--root", root, "context", args.task];
    if (args.agent) command.push("--agent", args.agent);
    if (args.view) command.push("--view", args.view);
    if (args.asOf) command.push("--as-of", args.asOf);
    result = run(command.slice(1));
  } else if (name === "loombox_next") {
    const command = ["--root", root, "next", args.task];
    if (args.agent) command.push("--agent", args.agent);
    result = run(command);
  } else if (name === "loombox_why") {
    result = run(["--root", root, "why", args.task, args.field]);
  } else if (name === "loombox_check") {
    result = run(["--root", root, "check", args.task]);
  } else if (name === "loombox_list") {
    result = run(["--root", root, "--json", "list"]);
  } else if (name === "loombox_retract_fact") {
    result = run([
      "--root",
      root,
      "retract-fact",
      args.task,
      args.subject,
      args.predicate,
    ]);
  } else if (name === "loombox_retract_observation") {
    result = run(["--root", root, "retract-observation", args.task, args.id]);
  } else if (name === "loombox_retract_artifact") {
    result = run(["--root", root, "retract-artifact", args.task, args.id]);
  } else if (name === "loombox_retract_decision") {
    result = run(["--root", root, "retract-decision", args.task, args.id]);
  } else if (name === "loombox_clear_field") {
    result = run(["--root", root, "clear-field", args.task, args.field]);
  } else {
    return { isError: true, content: [{ type: "text", text: `unknown tool ${name}` }] };
  }
  return {
    isError: result.code !== 0,
    content: [{ type: "text", text: (result.stdout || result.stderr).trim() }],
  };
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
      serverInfo: { name: "loombox", version: "0.1.0" },
    });
  } else if (request.method === "notifications/initialized") {
    return;
  } else if (request.method === "tools/list") {
    send({ tools: TOOLS });
  } else if (request.method === "tools/call") {
    send(callTool(request.params?.name, request.params?.arguments));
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