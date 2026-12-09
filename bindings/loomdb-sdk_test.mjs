#!/usr/bin/env node
// JS SDK（bindings/loomdb-sdk.mjs）运行时回归：常驻 bridge 后端（异步 API）。
// 覆盖：create/open/list、五类记忆写入与读出、stateHash 与 Python CLI 等价性、
//       snapshot/restore roundtrip、merge 收敛与幂等、fork、错误路径、
//       常驻专项（cache 省略 data、崩溃恢复、close 终止进程）。
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { existsSync } from "node:fs";
import { join, resolve } from "node:path";
import { after, before, test } from "node:test";
import LoomBox, { LoomError } from "../bindings/loomdb-sdk.mjs";

const REPO = resolve(import.meta.dirname, "..");
const CLI = join(REPO, "platform", "cli", "loombox.py");
// moon clean 只清 _build 不清 dist：半缺失时回退 dist 产物（同一构建输出）。
const BRIDGE_BUILD = join(REPO, "_build", "native", "release", "build", "cmd", "bridge", "bridge.exe");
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

let root;
let box;
let task;

before(async () => {
  root = mkdtempSync(join(tmpdir(), "loomdb-sdk-"));
  task = "sdk-issue-9";
  box = LoomBox.create(task, { root });
  await box.set("status", "in_progress");
  await box.fact("repo", "buildTool", "pnpm", "tool:scanner");
  await box.observe("pnpm test", "pass", "all green");
  await box.decide("which registry", "use internal mirror", "faster and pinned", {
    dependsOn: ["repo:buildTool"],
  });
  await box.artifact("report", "file://report.md", "sha256:abc");
});

after(() => {
  if (box && box.bridge) box.bridge.close();
  rmSync(root, { recursive: true, force: true });
});

test("create/open/list/metadata roundtrip", () => {
  const opened = LoomBox.open(task, { root });
  assert.equal(opened.task, task);
  assert.equal(opened.agent, "agent:planner");
  const boxes = LoomBox.list({ root });
  assert.ok(boxes.some((meta) => meta.task === task));
});

test("context exposes all five memory kinds written via JS SDK", async () => {
  const context = await box.context();
  assert.equal(context.status, "in_progress");
  assert.equal(context.facts[0].object, "pnpm");
  assert.equal(context.observations[0].status, "pass");
  assert.ok(context.currentDecision || (context.decisions && context.decisions.length >= 1));
  assert.ok(context.artifacts && context.artifacts.length >= 1);
});

test("why traces the source chain", async () => {
  const why = await box.why("status");
  assert.ok(Array.isArray(why.chain));
  assert.ok(why.chain.length >= 1);
});

test("timeline is strictly increasing by clock and audit is non-empty", async () => {
  const timeline = await box.timeline();
  assert.ok(timeline.length >= 5);
  for (let i = 1; i < timeline.length; i++) {
    assert.ok(timeline[i].clock > timeline[i - 1].clock);
  }
  assert.ok((await box.audit()).length > 0);
});

test("stateHash is stable across repeated calls", async () => {
  assert.equal(await box.stateHash(), await box.stateHash());
});

test("JS SDK stateHash equals Python CLI on the same event sequence", async () => {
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
    assert.equal(await box.stateHash(), expected);
  } finally {
    rmSync(cliRoot, { recursive: true, force: true });
  }
});

test("clearField falls back to default status open", async () => {
  await box.clearField("status");
  assert.equal((await box.context()).status, "open");
  await box.set("status", "in_progress");
});

test("retractFact removes the fact", async () => {
  await box.retractFact("repo", "buildTool");
  assert.equal((await box.context()).facts.length, 0);
  await box.fact("repo", "buildTool", "pnpm", "tool:scanner");
});

test("snapshot/restoreFromCheckpoint roundtrip preserves state hash", async () => {
  // stateHash 含 taskId → 不能拿不同 task 的盒子当对照；正确不变量：
  // restore = checkpoint + delta 全量重放，restore 前后 stateHash 必须不变
  const reference = LoomBox.create("sdk-restore-ref", { root });
  await reference.set("status", "blocked");
  await reference.fact("ci", "state", "red");
  const checkpoint = await reference.snapshot();
  assert.ok(checkpoint.clock >= 2);
  await reference.fact("ci", "state", "green");
  await reference.observe("ci", "pass", "fixed");
  const hashBefore = await reference.stateHash();
  const restored = await reference.restoreFromCheckpoint();
  assert.equal(restored.eventCount, 4);
  assert.equal(await reference.stateHash(), hashBefore);
});

test("merge is CRDT-convergent and idempotent", async () => {
  const base = LoomBox.create("sdk-merge-base", { root });
  await base.set("status", "in_progress");
  await base.fact("repo", "lang", "moonbit");
  const forkA = await base.fork("sdk-merge-a");
  const forkB = await base.fork("sdk-merge-b");
  // fork 继承同一 author；fork 后必须以不同 author 演化——同 author+seq 产生
  // 相同 id 不同内容会触发编号碰撞（E_INVALID_EVENT，既有不可合并语义），
  // 真实 multi-agent 用法即不同 author（scripts/multi_agent_demo.py 场景 3）。
  // 此断言同时防旧回归：saveSnapshot 修复前 merge 吃到 fork 时刻的陈旧快照，
  // fork 后演化被静默丢弃而旧断言未查内容。
  const alpha = LoomBox.open("sdk-merge-a", { root, agent: "agent:alpha" });
  const beta = LoomBox.open("sdk-merge-b", { root, agent: "agent:beta" });
  await alpha.set("status", "blocked");
  await alpha.fact("deploy", "env", "staging");
  await beta.set("status", "done");
  // beta 写不同 predicate：fact 同键 (subject,predicate) 同 lamport 时 LWW tie
  // 保留先合并者（不保证双值并存），不同键才双方必进——对齐 smoke 的 LWW 语义
  await beta.fact("deploy", "region", "prod");
  await base.merge(alpha);
  await base.merge(beta);
  const context = await base.context();
  const deployFacts = context.facts
    .filter((fact) => fact.subject === "deploy")
    .map((fact) => `${fact.predicate}=${fact.object}`)
    .sort();
  assert.deepEqual(deployFacts, ["env=staging", "region=prod"]); // 双方写入都进入合并结果
  assert.ok(context.facts.some((fact) => fact.predicate === "lang"));
  const hashAfterFirst = await base.stateHash();
  await base.merge(beta);
  assert.equal(await base.stateHash(), hashAfterFirst, "merge must be idempotent");
});

test("large events.jsonl (over 128KB) travels via stdin segment (no E2BIG)", async () => {
  // data 段改造收益面：events.jsonl 超 MAX_ARG_STRLEN(128KB) 后加载不再嵌 argv。
  // （ops 内单字段值仍受 argv 限制——CLI/Python SDK 同等的协议级约束，非本次范围。）
  const bigTask = "sdk-bigdata-1";
  const bigBox = LoomBox.create(bigTask, { root });
  for (let i = 0; i < 30; i++) {
    await bigBox.fact("data", `key${String(i).padStart(3, "0")}`, "v".repeat(5000));
  }
  const eventsBytes = bigBox.store.events(bigTask).length;
  assert.ok(eventsBytes > 128 * 1024, `expected >128KB events, got ${eventsBytes}`);
  assert.equal((await bigBox.timeline()).length, 30);
  // 跨 SDK 等价：Python CLI（stdin 段）读同一大文件，stateHash 必须一致
  const expected = JSON.parse(cli(root, "--json", "snapshot", bigTask).trim()).stateHash;
  assert.equal(await bigBox.stateHash(), expected);
});

test("Bridge._prepare declares v4 and omits data on cache hit", () => {
  const bridge = LoomBox.create("sdk-prepare-1", { root }).bridge;
  const [request, segments] = bridge._prepare({
    op: "merge",
    taskId: "t",
    data: "D\n",
    otherData: "O\n",
  });
  const parsed = JSON.parse(request);
  // P2 升级：JS 侧恢复声明 v4——当初回退 v3 的回归真凶（DBG 协议流污染+
  // 降级空盒毒化）已修复，v3/v4 大事件对照探针一致（scripts 侧 jsv4 探针）
  assert.equal(parsed.protocolVersion, 4);
  // v4 下 _apply 透传 lastSnapshotClock（节流锚）；本 payload 未提供故不输出
  assert.equal(parsed.data, "@@stdin");
  assert.equal(parsed.otherData, "@@stdin");
  assert.deepEqual(segments, ["D\n", "O\n"]); // data 段在前、otherData 段在后
  // 预置 cache 命中标记后再构造请求，验证省略 data；reload 强制传（外部写感知）
  bridge.cacheTasks.add("t");
  const [hitRequest, hitSegments] = bridge._prepare({
    op: "context",
    taskId: "t",
    data: "D\n",
  });
  assert.equal(JSON.parse(hitRequest).data, undefined); // cache 命中省略 data
  assert.deepEqual(hitSegments, []);
  const [reloadRequest, reloadSegments] = bridge._prepare({
    op: "context",
    taskId: "t",
    data: "D\n",
    reload: true,
  });
  assert.equal(JSON.parse(reloadRequest).data, "@@stdin"); // reload 强制传（外部写感知）
  assert.deepEqual(reloadSegments, ["D\n"]);
  const [emptyRequest] = bridge._prepare({ op: "apply", taskId: "t", data: "   " });
  assert.equal(JSON.parse(emptyRequest).data, undefined); // 空数据整字段不传
  const [explicitRequest] = bridge._prepare({ op: "x", protocolVersion: 1 });
  assert.equal(JSON.parse(explicitRequest).protocolVersion, 1); // 调用方显式声明则尊重
});

test("Bridge survives bridge process death and recovers", async () => {
  const survivor = LoomBox.create("sdk-survive-1", { root });
  await survivor.set("status", "a");
  const pid = survivor.bridge.proc.pid;
  process.kill(pid, "SIGKILL"); // 模拟崩溃
  await new Promise((resolveDelay) => setTimeout(resolveDelay, 50));
  // 下一次调用 respawn（cache 标记清空 → data 重传）→ 状态正确
  const context = await survivor.context();
  assert.equal(context.status, "a");
});

test("Bridge.close terminates the persistent bridge process", async () => {
  const closable = LoomBox.create("sdk-close-1", { root });
  await closable.set("status", "a");
  const proc = closable.bridge.proc;
  assert.ok(proc && proc.exitCode === null && proc.signalCode === null);
  closable.bridge.close();
  await new Promise((resolveExit) => {
    proc.once("exit", resolveExit);
    setTimeout(resolveExit, 1000);
  });
  assert.ok(
    proc.exitCode !== null || proc.signalCode !== null,
    "bridge should exit after close()",
  );
});

test("apply handles legacy full-events and v2 incremental bridge responses", async () => {
  // 响应侧双向兼容：旧协议回全量 events → 覆盖写；v2 回 appendedEvents → 追加写；空增量不写
  const fakeTask = "sdk-fakebridge-1";
  const fakeBox = LoomBox.create(fakeTask, { root });
  const calls = [];
  fakeBox.bridge = {
    call(payload) {
      calls.push(payload);
      if (calls.length === 1) return Promise.resolve({ ok: true, stateHash: "h1", events: "EV1\n" });
      if (calls.length === 2)
        return Promise.resolve({ ok: true, stateHash: "h2", appendedEvents: "EV2\n" });
      return Promise.resolve({ ok: true, stateHash: "h3", appendedEvents: "" });
    },
  };
  await fakeBox.set("status", "a");
  assert.equal(fakeBox.store.events(fakeTask), "EV1\n");
  assert.equal(calls[0].data, ""); // _apply 层传原始 _data()，标记化在 Bridge 内
  await fakeBox.set("status", "b");
  assert.equal(fakeBox.store.events(fakeTask), "EV1\nEV2\n");
  assert.equal(calls[1].data, "EV1\n");
  await fakeBox.set("status", "c");
  assert.equal(fakeBox.store.events(fakeTask), "EV1\nEV2\n"); // 空增量不写
});

test("error paths surface LoomError codes", async () => {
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
  await noCheckpoint.set("status", "open");
  await assert.rejects(
    () => noCheckpoint.restoreFromCheckpoint(),
    (error) => error instanceof LoomError && error.code === "E_NO_CHECKPOINT",
  );
});

// ── 存储加密（encryptBox）专项 ──────────────────────────────

test("encrypted box: create with encrypt, transparent read/write, reopen parity", async () => {
  const encRoot = mkdtempSync(join(tmpdir(), "loomdb-enc-"));
  const passphrase = "sdk-enc-密钥-测试";
  try {
    const encBox = LoomBox.create("enc-issue-1", {
      root: encRoot,
      encrypt: true,
      passphrase,
    });
    await encBox.set("goal", "机密目标");
    await encBox.fact("svc", "status", "ok");
    const hashBefore = await encBox.stateHash();
    // 磁盘是密文（行级 ENC1 / 容器 LOOMBOX-ENC1）
    const rawEvents = readFileSync(encBox.eventsPath, "utf8");
    assert.ok(rawEvents.startsWith("ENC1:"), "events.jsonl must be encrypted on disk");
    await encBox.snapshot();
    // checkpoint.json 总是落盘（v2 协议下小盒 bridge 可能省略 box.snapshot）
    assert.ok(
      readFileSync(encBox.store.checkpointPath("enc-issue-1"), "utf8").startsWith(
        "LOOMBOX-ENC1 ",
      ),
      "checkpoint.json must be container-encrypted",
    );
    if (existsSync(encBox.store.snapshotPath("enc-issue-1"))) {
      assert.ok(
        readFileSync(encBox.store.snapshotPath("enc-issue-1"), "utf8").startsWith(
          "LOOMBOX-ENC1 ",
        ),
        "box.snapshot must be container-encrypted when present",
      );
    }
    // 重开自动解密：stateHash 与明文语义一致
    const reopened = LoomBox.open("enc-issue-1", { root: encRoot, passphrase });
    assert.equal(await reopened.stateHash(), hashBefore);
    assert.equal(
      reopened.events().split(/\r?\n/).filter((line) => line.trim()).length,
      2,
    );
    // 加密态追加写（O(增量) 路径）后仍可解密读回
    await reopened.set("goal", "机密目标二");
    const hashAfter = await reopened.stateHash();
    const again = LoomBox.open("enc-issue-1", { root: encRoot, passphrase });
    assert.equal(await again.stateHash(), hashAfter);
    // 错 key 拒绝（E_CRYPTO_FAILED 而非静默错读）
    await assert.rejects(
      () => LoomBox.open("enc-issue-1", { root: encRoot, passphrase: "wrong" }).stateHash(),
      (error) => error instanceof LoomError && error.code === "E_CRYPTO_FAILED",
    );
    // fork 继承加密（新 salt 隔离）
    const forked = await again.fork("enc-issue-1-fork");
    assert.ok(
      readFileSync(forked.eventsPath, "utf8").startsWith("ENC1:"),
      "fork of an encrypted box must stay encrypted",
    );
    assert.notEqual(
      forked.store.encryptionMeta("enc-issue-1-fork").salt,
      again.store.encryptionMeta("enc-issue-1").salt,
    );
  } finally {
    rmSync(encRoot, { recursive: true, force: true });
  }
});

test("encryptBox/decryptBox in-place conversion preserves stateHash", async () => {
  const convRoot = mkdtempSync(join(tmpdir(), "loomdb-conv-"));
  const passphrase = "convert-pass";
  try {
    const box = LoomBox.create("conv-issue", { root: convRoot });
    await box.set("goal", "g1");
    await box.fact("svc", "status", "ok");
    const hashPlain = await box.stateHash();
    // 明文 → 加密
    const encResult = await box.encryptBox(passphrase);
    assert.equal(encResult.scheme, "LOOMBOX-ENC1");
    assert.ok(readFileSync(box.eventsPath, "utf8").startsWith("ENC1:"));
    const reopened = LoomBox.open("conv-issue", { root: convRoot, passphrase });
    assert.equal(await reopened.stateHash(), hashPlain);
    // 加密 → 明文（往返）
    await reopened.decryptBox();
    assert.ok(!readFileSync(box.eventsPath, "utf8").startsWith("ENC1:"));
    const finalBox = LoomBox.open("conv-issue", { root: convRoot });
    assert.equal(await finalBox.stateHash(), hashPlain);
    // 已加密盒再 encryptBox 报错；明文盒 decryptBox 报错
    await finalBox.encryptBox(passphrase);
    await assert.rejects(
      () => LoomBox.open("conv-issue", { root: convRoot, passphrase }).encryptBox(passphrase),
      (error) => error instanceof LoomError && error.code === "E_INVALID_ARGUMENT",
    );
    await assert.rejects(
      () => LoomBox.create("conv-plain", { root: convRoot }).decryptBox(),
      (error) => error instanceof LoomError && error.code === "E_INVALID_ARGUMENT",
    );
  } finally {
    rmSync(convRoot, { recursive: true, force: true });
  }
});

test("encrypted box: no passphrase surfaces E_KEY_REQUIRED", async () => {
  const noKeyRoot = mkdtempSync(join(tmpdir(), "loomdb-nokey-"));
  const savedKey = process.env.LOOMBOX_KEY;
  delete process.env.LOOMBOX_KEY;
  try {
    LoomBox.create("nokey-issue", { root: noKeyRoot, encrypt: true });
    assert.fail("create with encrypt without key must fail");
  } catch (error) {
    assert.equal(error.code, "E_KEY_REQUIRED");
  } finally {
    if (savedKey !== undefined) process.env.LOOMBOX_KEY = savedKey;
    rmSync(noKeyRoot, { recursive: true, force: true });
  }
});
