// LoomDB 分布式同步 Phase 2 · 轻服务 Hub（设计文档 §7 Phase 2）
// 形态：无状态信箱的 HTTP 化（设计文档 §3.1——零归约零裁决，不触碰内核）。
// 端点：
//   GET  /{task}.bundle.jsonl[?since={clock}:{count}]   # 拉取（since=双锚增量切片）
//   PUT  /{task}.bundle.jsonl                            # 推送（覆盖写）
//   GET  /healthz                                        # 存活探测
// 鉴权：LOOMBOX_SYNC_TOKEN 非空时要求请求头 Authorization: Bearer <token>。
// 存储：--dir 指定的本地目录（对象存储模拟；URL 化部署时替换为桶即可）。
//
// 启动：node platform/sync-hub/server.mjs [--dir <hub目录>] [--port 7778]
import { createServer } from "node:http";
import { readFileSync, existsSync, mkdirSync, writeFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";

const dirArgIdx = process.argv.indexOf("--dir");
const DIR = resolve(
  dirArgIdx > 0 ? process.argv[dirArgIdx + 1] : process.env.LOOMBOX_SYNC_HUB_DIR || ".sync-hub",
);
const PORT = Number(process.env.LOOMBOX_SYNC_HUB_PORT || 7778);
const TOKEN = process.env.LOOMBOX_SYNC_TOKEN || "";

mkdirSync(DIR, { recursive: true });

function bundlePath(task) {
  // 任务名白名单：拒绝路径穿越（../、绝对路径、含 /）
  if (!/^[A-Za-z0-9._-]+$/.test(task)) {
    throw new Error("E_BAD_TASK");
  }
  return join(DIR, `${task}.bundle.jsonl`);
}

// 双锚增量切片：since={clock}:{count} → 返回 count 之后（clock > since clock
// 或行数超过 since count）的事件行。LOOMSYNC1 头携带全量锚，客户端可校验。
function sliceSince(fullText, since) {
  if (!since) return fullText;
  const m = since.match(/^(\d+):(\d+)$/);
  if (!m) return fullText;
  const lines = fullText.split("\n");
  const head = JSON.parse(lines[0]);
  const sinceClock = Number(m[1]);
  const sinceCount = Number(m[2]);
  const eventLines = lines.slice(1).filter((l) => l.trim());
  const delta = eventLines.filter((l) => {
    try {
      return JSON.parse(l).clock > sinceClock;
    } catch {
      return false;
    }
  });
  // 锚不符（对端落后于切片能力）→ 全量兜底（宁可慢不可丢）
  if (sinceClock > head.clock || sinceCount > head.count) {
    return fullText;
  }
  const slicedHead = JSON.stringify({ ...head, bundle: "LOOMSYNC1", sliced: true });
  return slicedHead + "\n" + delta.join("\n") + (delta.length ? "\n" : "");
}

function authOk(req) {
  if (!TOKEN) return true;
  const auth = req.headers.authorization || "";
  return auth === `Bearer ${TOKEN}`;
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url || "/", "http://localhost");
  let task = url.pathname.slice(1);
  try {
    if (url.pathname === "/healthz") {
      res.writeHead(200, { "content-type": "text/plain" });
      res.end("ok");
      return;
    }
    // URL 路径带 .bundle.jsonl 后缀（CLI 约定）——剥掉还原 task 名
    if (task.endsWith(".bundle.jsonl")) {
      task = task.slice(0, -".bundle.jsonl".length);
    }
    if (!task) {
      res.writeHead(404, { "content-type": "text/plain" });
      res.end("not found");
      return;
    }
    if (!authOk(req)) {
      res.writeHead(401, { "content-type": "text/plain" });
      res.end("E_UNAUTHORIZED");
      return;
    }
    const bp = bundlePath(task);
    if (req.method === "PUT") {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const body = Buffer.concat(chunks);
      // 基本校验：LOOMSYNC1 头
      const headText = body.toString("utf8").split("\n")[0] || "";
      if (!headText.startsWith("LOOMSYNC1") && !headText.startsWith('{"bundle":"LOOMSYNC1"')) {
        res.writeHead(400, { "content-type": "text/plain" });
        res.end("E_BAD_BUNDLE");
        return;
      }
      // Phase 2.5 评估结论：Hub 侧按 id 合并（merge-on-put）与 CLI
      // sync-import 的按 id 合并落盘（2598931）双重合并冗余且引入
      // 头锚失真缺陷（实测 E_IMPORT_FAILED）——保留覆盖写，竞态由
      // CLI 侧解决（sync-push 先 pull 合并 + sync-import 按 id 合并
      // 落盘不依赖 appended）。合并失败回退覆盖写的防御逻辑同样冗余。
      writeFileSync(bp, body);
      const size = statSync(bp).size;
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true, task, size }));
      return;
    }
    if (req.method === "GET") {
      if (!existsSync(bp)) {
        res.writeHead(404, { "content-type": "text/plain" });
        res.end("E_NO_BUNDLE");
        return;
      }
      const full = readFileSync(bp, "utf8");
      const sliced = sliceSince(full, url.searchParams.get("since") || "");
      res.writeHead(200, { "content-type": "text/plain; charset=utf-8" });
      res.end(sliced);
      return;
    }
    res.writeHead(405, { "content-type": "text/plain" });
    res.end("method not allowed");
  } catch (error) {
    res.writeHead(400, { "content-type": "text/plain" });
    res.end(`E_HUB: ${String(error.message || error)}`);
  }
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`LoomDB Sync Hub → http://127.0.0.1:${PORT}/  (dir=${DIR} token=${TOKEN ? "on" : "off"})`);
});
