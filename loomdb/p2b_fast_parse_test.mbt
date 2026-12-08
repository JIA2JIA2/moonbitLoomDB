///|
/// 快路径等价性回归：覆盖 plain / 中文+emoji(无转义,走快路径) /
/// 含引号反斜杠换行(有转义,回落标准解析) / validFrom+validTo+source(快路径可选字段) /
/// confidence(回落标准解析) / 非 fact(observation/decision)。整包 roundtrip 必须逐字节一致。
test "event fast path roundtrip covers plain/unicode/special/confidence" {
  let box = expect(@loomdb.create_box("fp", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo", "plain", "value"))
  let _ = expect(box.put_fact("仓库", "中文键", "中文值😀"))
  let _ = expect(
    box.put_fact("esc", "quote", "has\"dq\" and \\ backslash \n newline \t tab"),
  )
  let _ = expect(
    box.put_fact(
      "vf", "k", "v",
      valid_from="2026-01-01", valid_to="2026-12-31", source="agent:s",
    ),
  )
  let _ = expect(box.put_fact("conf", "k", "v", confidence=0.85))
  let _ = expect(box.add_observation("tool", "ok", "summary", task_id="fp"))
  let _ = expect(box.add_decision("q?", "yes", "because"))
  let jsonl = box.export_events_jsonl()
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "fp", agent_id="agent:a"),
  )
  assert_eq(restored.event_count(), box.event_count())
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_events_jsonl(), jsonl)
  assert_eq(restored.export_text(), box.export_text())
}

///|
/// 扩展快路径 kind 回归：task / artifact / merge-strategy 的 export->import 必须逐字节一致。
test "event fast path roundtrip covers task/artifact/merge-strategy" {
  let box = expect(@loomdb.create_box("fp2", agent_id="agent:a"))
  let _ = expect(box.set_task("fp2", "status", "blocked"))
  let _ = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let _ = expect(box.set_merge_strategy("priority", "lww"))
  let jsonl = box.export_events_jsonl()
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "fp2", agent_id="agent:a"),
  )
  assert_eq(restored.event_count(), box.event_count())
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_events_jsonl(), jsonl)
  assert_eq(restored.export_text(), box.export_text())
}