///|
/// P2-e：origin/display 辅助索引必须在大量碰撞、retract、增量 apply 与
/// compact 之后仍与实体状态一致（索引是派生结构，不得影响状态哈希）。
test "entity indexes stay correct under heavy collisions" {
  let a = expect(@loomdb.create_box("p2e-index", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("p2e-index", agent_id="agent:b"))
  for i in 0..<30 {
    let suffix = i.to_string()
    let _ = expect(a.add_decision("qa" + suffix, "ca" + suffix, ""))
    let _ = expect(b.add_decision("qb" + suffix, "cb" + suffix, ""))
    let _ = expect(a.add_observation("ta", "pass", "a" + suffix))
    let _ = expect(b.add_observation("tb", "fail", "b" + suffix))
    let _ = expect(
      a.add_artifact("na" + suffix, "a" + suffix + ".txt", "sha256:a" + suffix),
    )
    let _ = expect(
      b.add_artifact("nb" + suffix, "b" + suffix + ".txt", "sha256:b" + suffix),
    )
  }
  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  assert_eq(forward.state_hash(), backward.state_hash())
  assert_eq(forward.list_decisions().length(), 60)
  let context = expect(forward.context("agent:observer", "p2e-index"))
  assert_eq(context.observations.length(), 60)
  assert_eq(context.artifacts.length(), 60)

  // 增量 apply 与全量 rebuild 必须等价（索引不得改变归约结果）。
  let incremental = expect(
    @loomdb.create_box("p2e-index", agent_id="agent:a"),
  )
  let _ = incremental.apply_events_incremental(forward.events())
  assert_eq(incremental.state_hash(), forward.state_hash())

  // compact 后索引由重建逻辑恢复，导出/导入哈希保持一致。
  let report = expect(forward.compact())
  assert_true(report.removed > 0)
  let restored = expect(@loomdb.import_box(forward.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), forward.state_hash())
}

///|
/// P2-e：retract 后辅助索引必须移除对应实体，避免已删编号仍可解析。
test "entity indexes drop retracted entities" {
  let box = expect(@loomdb.create_box("p2e-retract", agent_id="agent:a"))
  let d1 = expect(box.add_decision("q1", "c1", ""))
  let d1_id = match d1.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(box.add_decision("q2", "c2", ""))
  let o1 = expect(box.add_observation("t1", "fail", "failed"))
  let o1_id = match o1.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let _ = expect(box.add_observation("t2", "pass", "ok"))
  let a1 = expect(box.add_artifact("a1", "a1.txt", "sha256:a1"))
  let a1_id = match a1.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let _ = expect(box.add_artifact("a2", "a2.txt", "sha256:a2"))

  let _ = expect(box.retract_decision(d1_id))
  let _ = expect(box.retract_observation(o1_id))
  let _ = expect(box.retract_artifact(a1_id))
  assert_eq(box.list_decisions().length(), 1)
  let context = expect(box.context("agent:a", "p2e-retract"))
  assert_eq(context.observations.length(), 1)
  assert_eq(context.artifacts.length(), 1)

  // 删后再以同一逻辑编号查询不得命中已删实体。
  let retracted = box.why_decision(d1_id).unwrap_err()
  assert_eq(retracted.code(), "E_DECISION_NOT_FOUND")

  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
}

///|
/// P2-e：产物 content_hash 索引必须随 retract 移除，删后同 hash 再写应重新计入。
test "artifact hash index stays consistent across retract" {
  let box = expect(@loomdb.create_box("p2e-art-hash", agent_id="agent:a"))
  let first = expect(box.add_artifact("a1", "a1.txt", "sha256:h1"))
  let first_id = match first.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let _ = expect(box.add_artifact("a2", "a2.txt", "sha256:h2"))
  // 同 hash 去重：不新增实体。
  let _ = expect(box.add_artifact("a1-dup", "a1-dup.txt", "sha256:h1"))
  let context = expect(box.context("agent:a", "p2e-art-hash"))
  assert_eq(context.artifacts.length(), 2)

  let _ = expect(box.retract_artifact(first_id))
  let after = expect(box.context("agent:a", "p2e-art-hash"))
  assert_eq(after.artifacts.length(), 1)

  // 已删实体的 hash 不应再遮蔽同 hash 的新产物。
  let _ = expect(box.add_artifact("a3", "a3.txt", "sha256:h1"))
  let final_context = expect(box.context("agent:a", "p2e-art-hash"))
  assert_eq(final_context.artifacts.length(), 2)
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  let restored_context = expect(
    restored.context("agent:copy", "p2e-art-hash"),
  )
  assert_eq(restored_context.artifacts.length(), 2)
  assert_eq(restored.state_hash(), before_hash)
}

///|
/// has_base 在 compact 前后正确反映是否存在归约基座（bridge merge 响应据此
/// 决定是否需要返回 snapshot）。
test "has_base reflects compaction state" {
  let box = expect(@loomdb.create_box("p2e-base", agent_id="agent:a"))
  let _ = expect(box.set_task("p2e-base", "status", "done"))
  let _ = expect(box.put_fact("repo", "k", "v"))
  assert_false(box.has_base())
  let report = expect(box.compact())
  assert_true(report.removed > 0)
  assert_true(box.has_base())
}