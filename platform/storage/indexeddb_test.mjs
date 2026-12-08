#!/usr/bin/env node
// IndexedDB 存储适配层（platform/storage/indexeddb.mjs）运行时回归：
// fake-indexeddb 模拟浏览器 API，覆盖 CRUD、list、checkpoint 全流程与错误码。
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import "fake-indexeddb/auto";
import IndexedDBStore from "./indexeddb.mjs";

function newStore() {
  return new IndexedDBStore({ databaseName: `loombox-test-${randomUUID()}` });
}

test("create/put/get/events/saveEvents roundtrip", async () => {
  const store = newStore();
  await store.create("issue-1", "agent:planner");
  assert.deepEqual(await store.metadata("issue-1"), {
    task: "issue-1",
    agent: "agent:planner",
  });
  await store.saveEvents("issue-1", "{\"id\":\"a#1\"}\n");
  assert.equal(await store.events("issue-1"), "{\"id\":\"a#1\"}\n");
  const record = await store.get("issue-1");
  assert.equal(record.task, "issue-1");
  assert.ok(record.updatedAt > 0);
});

test("duplicate create reports E_BOX_EXISTS", async () => {
  const store = newStore();
  await store.create("dup", "agent:planner");
  await assert.rejects(
    () => store.create("dup", "agent:planner"),
    (error) => error.code === "E_BOX_EXISTS",
  );
});

test("missing task reports E_TASK_NOT_FOUND on metadata/events/saveEvents", async () => {
  const store = newStore();
  await assert.rejects(
    () => store.metadata("ghost"),
    (error) => error.code === "E_TASK_NOT_FOUND",
  );
  await assert.rejects(
    () => store.events("ghost"),
    (error) => error.code === "E_TASK_NOT_FOUND",
  );
  await assert.rejects(
    () => store.saveEvents("ghost", ""),
    (error) => error.code === "E_TASK_NOT_FOUND",
  );
});

test("list returns boxes sorted by task", async () => {
  const store = newStore();
  await store.create("b-second", "agent:b");
  await store.create("a-first", "agent:a");
  const boxes = await store.list();
  assert.deepEqual(boxes, [
    { task: "a-first", agent: "agent:a" },
    { task: "b-second", agent: "agent:b" },
  ]);
});

test("checkpoint write/has/read/delta/clear full flow", async () => {
  const store = newStore();
  await store.create("cp-task", "agent:planner");
  await store.saveEvents("cp-task", [
    "{\"id\":\"a#1\",\"clock\":1}",
    "{\"id\":\"a#2\",\"clock\":2}",
  ].join("\n"));
  await store.writeCheckpoint("cp-task", 2, "{\"id\":\"a#1\",\"clock\":1}\n{\"id\":\"a#2\",\"clock\":2}\n");
  assert.equal(await store.hasCheckpoint("cp-task"), true);
  const checkpoint = await store.readCheckpoint("cp-task");
  assert.equal(checkpoint.clock, 2);
  assert.equal(checkpoint.task, "cp-task");
  // 追加 delta（clock > 2）后 deltaEvents 只返回增量
  await store.saveEvents("cp-task", [
    "{\"id\":\"a#1\",\"clock\":1}",
    "{\"id\":\"a#2\",\"clock\":2}",
    "{\"id\":\"a#3\",\"clock\":3}",
  ].join("\n"));
  assert.equal(await store.deltaEvents("cp-task"), "{\"id\":\"a#3\",\"clock\":3}");
  // 无 checkpoint 时 deltaEvents 返回全部事件
  await store.clearCheckpoint("cp-task");
  assert.equal(await store.hasCheckpoint("cp-task"), false);
  assert.equal((await store.deltaEvents("cp-task")).split("\n").length, 3);
});

test("readCheckpoint without checkpoint reports E_NO_CHECKPOINT", async () => {
  const store = newStore();
  await store.create("no-cp", "agent:planner");
  await assert.rejects(
    () => store.readCheckpoint("no-cp"),
    (error) => error.code === "E_NO_CHECKPOINT",
  );
});

test("remove deletes the record", async () => {
  const store = newStore();
  await store.create("gone", "agent:planner");
  await store.remove("gone");
  assert.equal(await store.get("gone"), null);
  assert.deepEqual(await store.list(), []);
});
