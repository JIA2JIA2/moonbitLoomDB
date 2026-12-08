#!/usr/bin/env node
// JS SDK（bindings/loomdb-sdk.mjs）运行时回归：真实 native bridge one-shot 后端。
// 覆盖：create/open/list、五类记忆写入与读出、stateHash 与 Python CLI 等价性、
//       snapshot/restore roundtrip、merge 收敛与幂等、fork、错误路径。
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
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
  forkA.set("status", "blocked");
  forkA.fact("deploy", "env", "staging");
  forkB.set("status", "done");
  forkB.fact("deploy", "env", "prod");
  base.merge(forkA);
  base.merge(forkB);
  const hashAfterFirst = base.stateHash();
  base.merge(forkB);
  assert.equal(base.stateHash(), hashAfterFirst, "merge must be idempotent");
  assert.equal(base.store.list().length >= 4, true);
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
