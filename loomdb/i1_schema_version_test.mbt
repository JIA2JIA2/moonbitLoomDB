// ──────────────────────────────────────────────────────────────
// I1 事件 schema 版本字段（轨道 I 语义扩展）：schema_version 为事件元数据，
// 不进 canonical/stateHash，仅 JSONL 导出/导入携带。旧事件无此字段导入时
// 缺省 = 1。
// ──────────────────────────────────────────────────────────────

///|
// I1：schemaVersion 字段出现在导出的 JSONL 中。
test "I1 schemaVersion appears in exported JSONL" {
  let box = expect(@loomdb.create_box("i1-export", agent_id="agent:writer"))
  let _ = expect(box.put_fact("s", "p", "v1"))
  let jsonl = box.export_events_jsonl()
  assert_true(jsonl.contains("\"schemaVersion\":1"))
}

///|
// I1：schema_version 不影响 stateHash——写入前后 stateHash 仅由事件内容决定。
test "I1 schemaVersion does not affect stateHash" {
  let box = expect(@loomdb.create_box("i1-hash", agent_id="agent:writer"))
  let _ = expect(box.put_fact("s", "p", "v1"))
  let before = box.state_hash()
  // 重新导出再导入——stateHash 应一致（schema_version 不进 canonical）。
  let jsonl = box.export_events_jsonl()
  let reimported = expect(
    @loomdb.import_events_jsonl(jsonl, "i1-hash", agent_id="agent:writer"),
  )
  assert_eq(reimported.state_hash(), before)
}

///|
// I1：旧事件 JSONL（无 schemaVersion 字段）导入时缺省 = 1。
test "I1 legacy JSONL without schemaVersion defaults to 1" {
  // 手工构造无 schemaVersion 的旧事件行。
  let legacy = "{\"id\":\"agent:a#1\",\"author\":\"agent:a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"v1\"}\n"
  let box = expect(
    @loomdb.import_events_jsonl(legacy, "i1-legacy", agent_id="agent:agent:a"),
  )
  let jsonl = box.export_events_jsonl()
  assert_true(jsonl.contains("\"schemaVersion\":1"))
}
