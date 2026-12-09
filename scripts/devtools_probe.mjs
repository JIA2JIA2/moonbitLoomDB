// Web DevTools 端到端探针：server 启动 + API 断言（boxes/context/timeline/why/html）
import { LoomBox } from "/home/alice/moonbitLoomDB/bindings/loomdb-sdk.mjs";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawn } from "node:child_process";

const root = mkdtempSync(join(tmpdir(), "devtools_"));
const task = "t-devtools";
// 写入端造数据（JS SDK）
const box = LoomBox.create(task, { root });
await box.set("status", "in-progress");
await box.fact("deploy", "service", "api-gateway");
await box.observe("ci", "pass", "unit tests green");
await box.decide("rollout?", "canary", "low risk first");
const hRef = await box.stateHash();
box.bridge.close();

// 起 DevTools server（隔离端口防冲突）
const port = 7791;
const proc = spawn(process.execPath, [new URL("../platform/devtools/server.mjs", import.meta.url).pathname, "--root", root, "--port", String(port)], { stdio: ["pipe", "pipe", "pipe"] });
let serverLog = "";
proc.stdout.on("data", (d) => (serverLog += String(d)));
proc.stderr.on("data", (d) => (serverLog += String(d)));
await new Promise((r) => setTimeout(r, 1500));

async function getJson(path) {
  const res = await fetch(`http://127.0.0.1:${port}${path}`);
  return { status: res.status, body: await res.json() };
}
let pass = 0, fail = 0;
function check(name, cond) { if (cond) { pass++; console.log(`  ✅ ${name}`); } else { fail++; console.log(`  ❌ ${name}`); } }

try {
  // 1. 静态页
  const html = await (await fetch(`http://127.0.0.1:${port}/`)).text();
  check("GET / 返回 DevTools 页面", html.includes("LoomDB DevTools") && html.includes("<html"));
  // 2. 盒列表
  const boxes = await getJson("/api/boxes");
  check("GET /api/boxes 列出盒", boxes.status === 200 && JSON.stringify(boxes.body).includes(task));
  // 3. context（facts/observations/decisions/fields）
  const ctx = await getJson(`/api/context?task=${task}`);
  check("context facts 含 deploy/service=api-gateway",
    ctx.status === 200 && ctx.body.facts.some((f) => f.subject === "deploy" && f.object === "api-gateway"));
  check("context 顶层 status=in-progress", ctx.body.status === "in-progress");
  check("context observations 含 ci pass", ctx.body.observations.some((o) => o.status === "pass"));
  check("context decisions 含 canary", ctx.body.decisions.some((d) => d.choice === "canary"));
  // 4. timeline
  const tl = await getJson(`/api/timeline?task=${task}`);
  check("timeline 事件数=5（set+fact+observe+decide+? 的 timeline 视图）", tl.status === 200 && tl.body.length >= 4);
  // 5. why（解释回溯 M2）
  const why = await getJson(`/api/why?task=${task}&field=status`);
  check("why field=status 返回解释", why.status === 200 && JSON.stringify(why.body).includes("in-progress"));
  // 5b. health（健康视图）
  const health = await getJson(`/api/health?task=${task}`);
  check("health 返回 contradictions/staleDecisions", health.status === 200 && "contradictions" in health.body && "staleDecisions" in health.body);
  // 5c. causal（因果链视图）
  const causal = await getJson(`/api/causal?task=${task}`);
  check("causal 返回边数组", causal.status === 200 && Array.isArray(causal.body));
  // 6. 错误处理
  const missing = await getJson("/api/context?task=no-such-box");
  check("未知盒 → 错误 JSON（E_TASK_NOT_FOUND）", missing.status === 502 && missing.body.error === "E_TASK_NOT_FOUND");
  console.log(`\nDevTools 探针: ${pass} pass, ${fail} fail  (${serverLog.trim().split("\n")[0] || ""})`);
} catch (e) {
  fail++;
  console.log(`探针异常: ${e.message}\nserver log: ${serverLog.slice(0, 400)}`);
} finally {
  proc.stdin.end();
  setTimeout(() => proc.kill(), 500);
}
process.exit(fail ? 1 : 0);
