#!/usr/bin/env node
// wasm ABI 层回归（bindings/loomdb.mjs）：真实 dist/loomdb.wasm 的加载、
// 导出探针、selftest 通过、缺导出模块的拒绝。
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import test from "node:test";
import { loadLoomDB } from "../bindings/loomdb.mjs";

const WASM = resolve(import.meta.dirname, "..", "dist", "loomdb.wasm");

test("loadLoomDB loads the real wasm and exposes the ABI surface", async () => {
  const db = await loadLoomDB(readFileSync(WASM));
  assert.equal(typeof db.abiVersion, "function");
  assert.equal(typeof db.selftest, "function");
  assert.equal(db.abiVersion(), 1);
});

test("wasm selftest passes (1 = Ok, 0 = Err)", async () => {
  const db = await loadLoomDB(readFileSync(WASM));
  assert.equal(db.selftest(), 1);
});

test("module without required exports is rejected with a clear error", async () => {
  // 最小合法 wasm 模块（magic + version），无任何导出
  const emptyModule = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]);
  await assert.rejects(
    () => loadLoomDB(emptyModule),
    (error) => /missing wasm export loomdb_abi_version/.test(error.message),
  );
});
