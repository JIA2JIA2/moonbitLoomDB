// LoomDB Web DevTools · 本地可视化服务（P3 平台功能）
// 形态：Node 静态页 + 只读 API（persistent bridge 宿主，复用 MCP server 的
// 数据读取实现——落后检测/组合段/双锚不另造第四处同步点）。
//
// 启动：node platform/devtools/server.mjs [--root <dir>] [--port 7777]
// 端口：LOOMBOX_DEVTOOLS_PORT（默认 7777）
// 只读：不提供写 API（写入走 SDK/CLI/MCP），DevTools 是观察镜。
import { createServer } from "node:http";
import { readFileSync, existsSync, statSync } from "node:fs";
import { join, resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { LoomError, PersistentBridge } from "../mcp/bridge.mjs";
import {
  dataContent,
  listBoxes,
  readBoxAgent,
  updateFingerprint,
} from "../mcp/server.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const rootArgIdx = process.argv.indexOf("--root");
const ROOT = resolve(
  rootArgIdx > 0 ? process.argv[rootArgIdx + 1] : process.env.LOOMBOX_ROOT || ".loombox",
);
const PORT = Number(
  process.env.LOOMBOX_DEVTOOLS_PORT ||
    (process.argv.indexOf("--port") > 0
      ? process.argv[process.argv.indexOf("--port") + 1]
      : 7777),
);

const bridge = new PersistentBridge();

// ── API 处理 ────────────────────────────────────────────────────
async function api(reqUrl) {
  const url = new URL(reqUrl, "http://localhost");
  const path = url.pathname;
  const q = url.searchParams;
  if (path === "/api/boxes") {
    return { boxes: listBoxes(ROOT) };
  }
  const task = q.get("task");
  if (!task) throw new LoomError("E_TASK_NOT_FOUND", "(missing ?task=)");
  if (!existsSync(join(ROOT, task))) {
    throw new LoomError("E_TASK_NOT_FOUND", task);
  }
  const agent = q.get("agent") || readBoxAgent(ROOT, task);
  const data = dataContent(ROOT, task);
  // 外部写感知：DevTools 每次请求后刷新指纹，与 MCP 语义一致
  updateFingerprint(ROOT, task);
  switch (path) {
    case "/api/context":
      return (await bridge.call({ op: "context", taskId: task, agentId: agent, data })).context;
    case "/api/timeline":
      return (await bridge.call({ op: "timeline", taskId: task, agentId: agent, data })).timeline;
    case "/api/events":
      return { events: (await bridge.call({ op: "events", taskId: task, agentId: agent, data })).events };
    case "/api/causal":
      return (await bridge.call({ op: "causal", taskId: task, agentId: agent, data })).edges;
    case "/api/health":
      return (await bridge.call({ op: "health", taskId: task, agentId: agent, data })).health;
    case "/api/why": {
      const field = q.get("field");
      if (!field) throw new LoomError("E_TASK_NOT_FOUND", "(missing ?field=)");
      return (await bridge.call({ op: "why", taskId: task, agentId: agent, data, field })).why;
    }
    default:
      throw new LoomError("E_TASK_NOT_FOUND", `unknown api: ${path}`);
  }
}

// ── HTTP server ─────────────────────────────────────────────────
const server = createServer(async (req, res) => {
  const reqUrl = req.url || "/";
  try {
    if (reqUrl === "/" || reqUrl === "/index.html") {
      const html = readFileSync(join(here, "devtools.html"), "utf8");
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      res.end(html);
      return;
    }
    if (reqUrl.startsWith("/api/")) {
      const body = JSON.stringify(await api(reqUrl));
      res.writeHead(200, { "content-type": "application/json; charset=utf-8" });
      res.end(body);
      return;
    }
    res.writeHead(404, { "content-type": "text/plain; charset=utf-8" });
    res.end("not found");
  } catch (error) {
    const code = error instanceof LoomError ? error.code : "E_BRIDGE_FAILED";
    res.writeHead(502, { "content-type": "application/json; charset=utf-8" });
    res.end(JSON.stringify({ error: code, message: String(error.message || error) }));
  }
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`LoomDB DevTools → http://127.0.0.1:${PORT}/  (root=${ROOT})`);
});
