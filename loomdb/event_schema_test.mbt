///|
test "event json exposes required fields and roundtrips" {
  let box = expect(@loomdb.create_box("event-schema", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "tool", "pnpm"))
  let _ = expect(box.add_dep("event-schema", "observation:o1"))
  let jsonl = box.export_events_jsonl()
  let mut lines = 0
  for line in jsonl.split("\n") {
    if line.trim().is_empty() {
      continue
    }
    lines = lines + 1
    for key in ["id", "type", "actor", "lamport", "payload", "refs"] {
      assert_true(line.contains("\"" + key + "\":"))
    }
    if line.contains("\"type\":\"dep\"") {
      assert_true(line.contains("\"refs\":[\"observation:o1\"]"))
    }
  }
  assert_true(lines >= 2)
  // 仍能解析回放（含旧字段），且状态哈希、导出字节稳定。
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "event-schema", agent_id="agent:copy"),
  )
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_events_jsonl(), jsonl)
}

///|
test "event json keeps legacy fields for backward compatibility" {
  let box = expect(@loomdb.create_box("event-legacy", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "tool", "pnpm"))
  let line = box.export_events_jsonl()
  assert_true(line.contains("\"author\":\"agent:planner\""))
  assert_true(line.contains("\"clock\":1"))
  assert_true(line.contains("\"kind\":\"fact\""))
  // 旧格式（无 type/actor/lamport/payload/refs）仍可导入。
  let legacy = "{\"id\":\"agent:planner#1\",\"author\":\"agent:planner\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"repo\",\"predicate\":\"tool\",\"object\":\"pnpm\"}"
  let restored = expect(
    @loomdb.import_events_jsonl(legacy, "event-legacy", agent_id="agent:copy"),
  )
  assert_eq(restored.event_count(), 1)
  assert_true(
    restored.export_events_jsonl().contains("\"subject\":\"repo\""),
  )
}