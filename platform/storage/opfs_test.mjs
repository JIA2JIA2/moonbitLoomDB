#!/usr/bin/env node
// OPFS 存储适配层（platform/storage/opfs.mjs）运行时回归：
// MemoryOPFS 模拟浏览器 OPFS 文件系统，覆盖 CRUD、list、checkpoint 全流程。
import assert from "node:assert/strict";
import test from "node:test";
import OPFSStore, { MemoryOPFS } from "./opfs.mjs";

function newStore() {
  const opfs = new MemoryOPFS();
  return new OPFSStore({ opfs, rootName: `loombox-test-${Math.random().toString(36).slice(2)}` });
}

test("create/metadata/events/saveEvents roundtrip", async () => {
  const store = newStore();
  await store.create("issue-1", "agent:planner");
  assert.deepEqual(await store.metadata("issue-1"), {
    task: "issue-1",
    agent: "agent:planner",
  });
  await store.saveEvents("issue-1", "{\"id\":\"a#1\"}\n");
  assert.equal(await store.events("issue-1"), "{\"id\":\"a#1\"}\n");
});

test("duplicate create reports E_BOX_EXISTS", async () => {
  const store = newStore();
  await store.create("dup", "agent:planner");
  await assert.rejects(
    () => store.create("dup", "agent:planner"),
    (error) => error.code === "E_BOX_EXISTS",
  );
});

test("missing task reports E_TASK_NOT_FOUND", async () => {
  const store = newStore();
  await assert.rejects(
    () => store.metadata("ghost"),
    (error) => error.code === "E_TASK_NOT_FOUND",
  );
  await assert.rejects(
    () => store.events("ghost"),
    (error) => error.code === "E_TASK_NOT_FOUND",
  );
});

test("list returns all created boxes", async () => {
  const store = newStore();
  await store.create("task-a", "agent:planner");
  await store.create("task-b", "agent:executor");
  const list = await store.list();
  assert.deepEqual(list, [
    { task: "task-a", agent: "agent:planner" },
    { task: "task-b", agent: "agent:executor" },
  ]);
});

test("remove deletes all box files", async () => {
  const store = newStore();
  await store.create("todo", "agent:planner");
  await store.saveEvents("todo", "{\"id\":\"a#1\"}\n");
  await store.writeCheckpoint("todo", 1, "{\"id\":\"a#1\"}\n", "abc123");
  await store.remove("todo");
  await assert.rejects(
    () => store.metadata("todo"),
    (error) => error.code === "E_TASK_NOT_FOUND",
  );
});

test("checkpoint write/read/clear roundtrip", async () => {
  const store = newStore();
  await store.create("issue-99", "agent:planner");
  await store.saveEvents("issue-99", "{\"id\":\"a#1\"}\n{\"id\":\"b#2\"}\n");
  assert.equal(await store.hasCheckpoint("issue-99"), false);
  await store.writeCheckpoint("issue-99", 1, "{\"id\":\"a#1\"}\n", "hash1");
  assert.equal(await store.hasCheckpoint("issue-99"), true);
  const cp = await store.readCheckpoint("issue-99");
  assert.equal(cp.task, "issue-99");
  assert.equal(cp.clock, 1);
  assert.equal(cp.stateHash, "hash1");
  await store.clearCheckpoint("issue-99");
  assert.equal(await store.hasCheckpoint("issue-99"), false);
});

test("missing checkpoint reports E_NO_CHECKPOINT", async () => {
  const store = newStore();
  await store.create("no-cp", "agent:planner");
  await assert.rejects(
    () => store.readCheckpoint("no-cp"),
    (error) => error.code === "E_NO_CHECKPOINT",
  );
});
