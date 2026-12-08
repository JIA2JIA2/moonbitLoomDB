#!/usr/bin/env node
// JS SDK（bindings/loomdb-sdk.mjs）运行时回归：真实 native bridge one-shot 后端。
// 覆盖：create/open/list、五类记忆写入与读出、stateHash 与 Python CLI 等价性、
//       snapshot/restore roundtrip、merge 收敛与幂等、fork、错误路径。
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { after, before, test } from "node:test";
import LoomBox, { LoomError } from "../bindings/loomdb-sdk.mjs";

const REPO = resolve(import.meta.dirname, "..");
const CLI = join(REPO, "platform", "cli", "loombox.py");
const BRIDGE = join(REPO, "_build", "native", "release", "build", "cmd", "bridge", "bridge.exe");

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

let root;
let box;
let task;

before(async () => {
  root = mkdtempSync(join(tmpdir(), "loomdb-sdk-"));
  task = "sdk-issue-9";
  box = LoomBox.create(task, { root });
  box.set("status", "in_progress");
  box.fact("repo", "buildTool", "pnpm", "tool:scanner");
  box.observe("pnpm test", "pass", "all green");
  box.decide("which registry", "use internal mirror", "faster and pinned", {
    dependsOn: ["repo:buildTool"],
  });
  box.artifact("report", "file://report.md", "sha256:abc");
});

after(() => {
  rmSync(root, { recursive: true, force: true });
});

test("create/open/list/metadata roundtrip", () => {
  const opened = LoomBox.open(task, { root });
  assert.equal(opened.task, task);
  assert.equal(opened.agent, "agent:planner");
  const boxes = LoomBox.list({ root });
  assert.ok(boxes.some((meta) => meta.task === task));
});

test("context exposes all five memory kinds written via JS SDK", () => {
  const context = box.context();
  assert.equal(context.status, "in_progress");
  assert.equal(context.facts[0].object, "pnpm");
  assert.equal(context.observations[0].status, "pass");
  assert.ok(context.currentDecision || (context.decisions && context.decisions.length >= 1));
  assert.ok(context.artifacts && context.artifacts.length >= 1);
});

test("why traces the source chain", () => {
  const why = box.why("status");
  assert.ok(Array.isArray(why.chain));
  assert.ok(why.chain.length >= 1);
});

test("timeline is strictly increasing by clock and audit is non-empty", () => {
  const timeline = box.timeline();
  assert.ok(timeline.length >= 5);
  for (let i = 1; i < timeline.length; i++) {
    assert.ok(timeline[i].clock > timeline[i - 1].clock);
  }
  assert.ok(box.audit().length > 0);
});

test("stateHash is stable across repeated calls", () => {
  assert.equal(box.stateHash(), box.stateHash());
});

test("JS SDK stateHash equals Python CLI on the same event sequence", () => {
  // stateHash 含 taskId 不含 root → 等价性须「同 taskId、不同 root」对照：
  // Python CLI 在独立 root 上写完全相同的序列到同名 task，最终 stateHash 必须一致
  const cliRoot = mkdtempSync(join(tmpdir(), "loomdb-cli-"));
  try {
    cli(cliRoot, "create", task, "--agent", "agent:planner");
    cli(cliRoot, "set", task, "status", "in_progress");
    cli(cliRoot, "fact", task, "repo", "buildTool", "pnpm", "--source", "tool:scanner");
    cli(cliRoot, "observe", task, "pnpm test", "pass", "all green");
    cli(
      cliRoot,
      "decide",
      task,
      "which registry",
      "use internal mirror",
      "faster and pinned",
      "--depends",
      "repo:buildTool",
    );
    cli(cliRoot, "artifact", task, "report", "file://report.md", "sha256:abc");
    const snapshotLine = cli(cliRoot, "--json", "snapshot", task).trim();
    assert.ok(snapshotLine.length > 0, `empty CLI snapshot output`);
    const expected = JSON.parse(snapshotLine).stateHash;
    assert.equal(box.stateHash(), expected);
  } finally {
    rmSync(cliRoot, { recursive: true, force: true });
  }
});

test("clearField falls back to default status open", () => {
  box.clearField("status");
  assert.equal(box.context().status, "open");
  box.set("status", "in_progress");
});

test("retractFact removes the fact", () => {
  box.retractFact("repo", "buildTool");
  assert.equal(box.context().facts.length, 0);
  box.fact("repo", "buildTool", "pnpm", "tool:scanner");
});

test("snapshot/restoreFromCheckpoint roundtrip preserves state hash", () => {
  // stateHash 含 taskId → 不能拿不同 task 的盒子当对照；正确不变量：
  // restore = checkpoint + delta 全量重放，restore 前后 stateHash 必须不变
  const reference = LoomBox.create("sdk-restore-ref", { root });
  reference.set("status", "blocked");
  reference.fact("ci", "state", "red");
  const checkpoint = reference.snapshot();
  assert.ok(checkpoint.clock >= 2);
  reference.fact("ci", "state", "green");
  reference.observe("ci", "pass", "fixed");
  const hashBefore = reference.stateHash();
  const restored = reference.restoreFromCheckpoint();
  assert.equal(restored.eventCount, 4);
  assert.equal(reference.stateHash(), hashBefore);
});

test("merge is CRDT-convergent and idempotent", () => {
  const base = LoomBox.create("sdk-merge-base", { root });
  base.set("status", "in_progress");
  base.fact("repo", "lang", "moonbit");
  const forkA = base.fork("sdk-merge-a");
  const forkB = base.fork("sdk-merge-b");
  // fork 继承同一 author；fork 后必须以不同 author 演化——同 author+seq 产生
  // 相同 id 不同内容会触发编号碰撞（E_INVALID_EVENT，既有不可合并语义），
  // 真实 multi-agent 用法即不同 author（scripts/multi_agent_demo.py 场景 3）。
  // 此断言同时防旧回归：saveSnapshot 修复前 merge 吃到 fork 时刻的陈旧快照，
  // fork 后演化被静默丢弃而旧断言未查内容。
  const alpha = LoomBox.open("sdk-merge-a", { root, agent: "agent:alpha" });
  const beta = LoomBox.open("sdk-merge-b", { root, agent: "agent:beta" });
  alpha.set("status", "blocked");
  alpha.fact("deploy", "env", "staging");
  beta.set("status", "done");
  // beta 写不同 predicate：fact 同键 (subject,predicate) 同 lamport 时 LWW tie
  // 保留先合并者（不保证双值并存），不同键才双方必进——对齐 smoke 的 LWW 语义
  beta.fact("deploy", "region", "prod");
  base.merge(alpha);
  base.merge(beta);
  const context = base.context();
  const deployFacts = context.facts
    .filter((fact) => fact.subject === "deploy")
    .map((fact) => `${fact.predicate}=${fact.object}`)
    .sort();
  assert.deepEqual(deployFacts, ["env=staging", "region=prod"]); // 双方写入都进入合并结果
  assert.ok(context.facts.some((fact) => fact.predicate === "lang"));
  const hashAfterFirst = base.stateHash();
  base.merge(beta);
  assert.equal(base.stateHash(), hashAfterFirst, "merge must be idempotent");
});

test("large events.jsonl (over 128KB) travels via stdin segment (no E2BIG)", () => {
  // data 段改造收益面：events.jsonl 超 MAX_ARG_STRLEN(128KB) 后加载不再嵌 argv。
  // （ops 内单字段值仍受 argv 限制——CLI/Python SDK 同等的协议级约束，非本次范围。）
  const bigTask = "sdk-bigdata-1";
  const bigBox = LoomBox.create(bigTask, { root });
  for (let i = 0; i < 30; i++) {
    bigBox.fact("data", `key${String(i).padStart(3, "0")}`, "v".repeat(5000));
  }
  const eventsBytes = bigBox.store.events(bigTask).length;
  assert.ok(eventsBytes > 128 * 1024, `expected >128KB events, got ${eventsBytes}`);
  assert.equal(bigBox.timeline().length, 30);
  // 跨 SDK 等价：Python CLI（stdin 段）读同一大文件，stateHash 必须一致
  const expected = JSON.parse(cli(root, "--json", "snapshot", bigTask).trim()).stateHash;
  assert.equal(bigBox.stateHash(), expected);
});

test("Bridge._prepare segments data/otherData and declares protocol v2", () => {
  const bridge = LoomBox.create("sdk-prepare-1", { root }).bridge;
  const [request, segments] = bridge._prepare({
    op: "merge",
    taskId: "t",
    data: "D\n",
    otherData: "O\n",
  });
  const parsed = JSON.parse(request);
  assert.equal(parsed.protocolVersion, 2);
  assert.equal(parsed.data, "@@stdin");
  assert.equal(parsed.otherData, "@@stdin");
  assert.deepEqual(segments, ["D\n", "O\n"]); // data 段在前、otherData 段在后
  const [emptyRequest, emptySegments] = bridge._prepare({
    op: "apply",
    taskId: "t",
    data: "   ",
    otherData: "",
  });
  const emptyParsed = JSON.parse(emptyRequest);
  assert.equal(emptyParsed.data, undefined);
  assert.equal(emptyParsed.otherData, undefined);
  assert.deepEqual(emptySegments, []);
  const [explicitRequest] = bridge._prepare({ op: "x", protocolVersion: 1 });
  assert.equal(JSON.parse(explicitRequest).protocolVersion, 1); // 调用方显式声明则尊重
});

test("apply handles legacy full-events and v2 incremental bridge responses", () => {
  // 响应侧双向兼容：旧协议回全量 events → 覆盖写；v2 回 appendedEvents → 追加写；空增量不写
  // （请求侧 protocolVersion/@@stdin 标记由真 Bridge._prepare 负责，上一个用例已覆盖）
  const fakeTask = "sdk-fakebridge-1";
  const fakeBox = LoomBox.create(fakeTask, { root });
  const calls = [];
  fakeBox.bridge = {
    call(payload) {
      calls.push(payload);
      if (calls.length === 1) return { ok: true, stateHash: "h1", events: "EV1\n" };
      if (calls.length === 2) return { ok: true, stateHash: "h2", appendedEvents: "EV2\n" };
      return { ok: true, stateHash: "h3", appendedEvents: "" };
    },
  };
  fakeBox.set("status", "a");
  assert.equal(fakeBox.store.events(fakeTask), "EV1\n");
  assert.equal(calls[0].data, ""); // _apply 层传原始 _data()，标记化在 Bridge 内
  fakeBox.set("status", "b");
  assert.equal(fakeBox.store.events(fakeTask), "EV1\nEV2\n");
  assert.equal(calls[1].data, "EV1\n");
  fakeBox.set("status", "c");
  assert.equal(fakeBox.store.events(fakeTask), "EV1\nEV2\n"); // 空增量不写
});

test("saveSnapshot removes stale snapshot file when bridge omits it", () => {
  // bridge 省略 snapshot = 无 compact 基座：旧 box.snapshot 必须删除，
  // 否则 _data() 会误用过期快照（对齐 Python save_snapshot(None) 语义）
  const staleTask = "sdk-stale-snap";
  const staleBox = LoomBox.create(staleTask, { root });
  const snapshotPath = join(root, encodeURIComponent(staleTask), "box.snapshot");
  writeFileSync(snapshotPath, "STALE", "utf8");
  staleBox.store.saveSnapshot(staleTask, undefined);
  assert.equal(existsSync(snapshotPath), false);
  staleBox.store.saveSnapshot(staleTask, "SNAP");
  assert.equal(readFileSync(snapshotPath, "utf8"), "SNAP");
});

test("error paths surface LoomError codes", () => {
  assert.throws(
    () => LoomBox.create(task, { root }),
    (error) => error instanceof LoomError && error.code === "E_BOX_EXISTS",
  );
  assert.throws(
    () => LoomBox.open("no-such-task", { root }),
    (error) => error instanceof LoomError && error.code === "E_TASK_NOT_FOUND",
  );
  assert.throws(
    () => LoomBox.create(".", { root }),
    (error) => error instanceof LoomError && error.code === "E_INVALID_ARGUMENT",
  );
  const noCheckpoint = LoomBox.create("sdk-no-cp", { root });
  noCheckpoint.set("status", "open");
  assert.throws(
    () => noCheckpoint.restoreFromCheckpoint(),
    (error) => error instanceof LoomError && error.code === "E_NO_CHECKPOINT",
  );
});
