// ──────────────────────────────────────────────────────────────
// F6 并行索引构建框架锁死：
// ① 分片索引构建结果与全量 rebuild_entity_indexes 等价
// ② 各分片独立构建不影响其他分片
// ③ 空分片不报错
// ──────────────────────────────────────────────────────────────

///|
test "f6: parallel_build_indexes equals rebuild_entity_indexes" {
  let box = unwrap_box(create_box("f6-parallel", agent_id="agent:planner"))
  unwrap_event(box.put_fact("f#1", "database", "PostgreSQL"))
  unwrap_event(box.add_observation("o#1", "monitor", "CPU 80%"))
  unwrap_event(box.add_artifact("a#1", "dist/app", "hash123"))
  unwrap_event(
    box.add_decision("Use PostgreSQL?", "Go", "We need relational data"),
  )

  // 全量重建
  box.rebuild_entity_indexes()
  let decision_full = box.decision_origin_index.length()
  let obs_full = box.observation_origin_index.length()
  let artifact_full = box.artifact_origin_index.length()
  let action_full = box.action_origin_index.length()

  // 清空所有索引
  box.decision_origin_index.clear()
  box.decision_display_index.clear()
  box.observation_origin_index.clear()
  box.observation_display_index.clear()
  box.artifact_origin_index.clear()
  box.artifact_display_index.clear()
  box.artifact_hash_index.clear()
  box.action_origin_index.clear()
  box.action_display_index.clear()

  // 分片构建
  box.parallel_build_indexes()
  assert_eq(box.decision_origin_index.length(), decision_full)
  assert_eq(box.observation_origin_index.length(), obs_full)
  assert_eq(box.artifact_origin_index.length(), artifact_full)
  assert_eq(box.action_origin_index.length(), action_full)
}

///|
test "f6: 单个分片独立构建不影响其他分片" {
  let box = unwrap_box(create_box("f6-single", agent_id="agent:planner"))
  unwrap_event(box.put_fact("f#1", "database", "PostgreSQL"))
  unwrap_event(box.add_observation("o#1", "monitor", "CPU 80%"))
  unwrap_event(box.add_artifact("a#1", "dist/app", "hash123"))

  // 全量重建作为基准
  box.rebuild_entity_indexes()
  let obs_count = box.observation_origin_index.length()
  let artifact_count = box.artifact_origin_index.length()

  // 只重建 observation 分片
  box.observation_origin_index.clear()
  box.observation_display_index.clear()
  box.build_observation_indexes()

  // observation 恢复，artifact 不受影响
  assert_eq(box.observation_origin_index.length(), obs_count)
  assert_eq(box.artifact_origin_index.length(), artifact_count)
}

///|
test "f6: 空分片不报错" {
  let box = unwrap_box(create_box("f6-empty", agent_id="agent:planner"))
  // 空盒直接分片构建
  box.parallel_build_indexes()
  assert_eq(box.decision_origin_index.length(), 0)
  assert_eq(box.observation_origin_index.length(), 0)
  assert_eq(box.artifact_origin_index.length(), 0)
}
