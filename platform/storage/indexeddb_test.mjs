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

// ── 存储加密（encryptBox）专项 ──────────────────────────────
import { Bridge } from "../../bindings/loomdb-sdk.mjs";

test("encrypted record: create with encrypt, transparent read/write", async () => {
  const store = newStore();
  const bridge = new Bridge();
  const encStore = new IndexedDBStore({
    databaseName: `loombox-enc-${randomUUID()}`,
    passphrase: "idb-加密-测试",
    cryptoBridge: bridge,
  });
  await encStore.create("enc-1", "agent:planner", true);
  assert.equal(
    (await encStore.get("enc-1")).encryption.scheme,
    "LOOMBOX-ENC1",
  );
  // 明文读出（create 后无事件为空串）
  // 写入一条加密态事件后再读
  await encStore.saveEvents("enc-1", '{\"id\":\"x#1\",\"clock\":1}\n');
  assert.ok(
    (await encStore.get("enc-1")).events.startsWith("ENC1:"),
    "record.events must be encrypted after saveEvents",
  );
  const ev2 = await encStore.events("enc-1");
  assert.equal(ev2.split("\n").filter((line) => line.trim()).length, 1);
  // 错 key 拒绝
  const wrongStore = new IndexedDBStore({
    databaseName: encStore.databaseName,
    passphrase: "wrong",
    cryptoBridge: bridge,
  });
  await assert.rejects(
    () => wrongStore.events("enc-1"),
    (error) => error.code === "E_KEY_REQUIRED" || error.message.includes("E_CRYPTO"),
  );
});

test("encrypted checkpoint roundtrip", async () => {
  const bridge = new Bridge();
  const store = new IndexedDBStore({
    databaseName: `loombox-cp-${randomUUID()}`,
    passphrase: "cp-加密",
    cryptoBridge: bridge,
  });
  await store.create("cp-1", "agent:planner", true);
  await store.saveEvents("cp-1", '{\"id\":\"b#10\",\"clock\":10}\n');
  await store.writeCheckpoint("cp-1", 5, "{\"id\":\"a#1\"}\n", "sha256:abc");
  const record = await store.get("cp-1");
  assert.ok(record.checkpoint.startsWith("LOOMBOX-ENC1 "), "checkpoint must be container-encrypted");
  assert.ok(record.checkpointEvents.startsWith("ENC1:"), "checkpointEvents must be encrypted");
  const cp = await store.readCheckpoint("cp-1");
  assert.equal(cp.clock, 5);
  const delta = await store.deltaEvents("cp-1");
  assert.ok(delta.includes("b#10"), delta);
});
