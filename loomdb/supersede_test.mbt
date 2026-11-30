///|
fn make_superseded_box() -> @loomdb.Box {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  for i in 0..<15 {
    let _ = expect(box.put_fact("repo", "f" + i.to_string(), "value"))
  }
  let old = expect(box.add_decision("how to fix", "patch directly", "fastest"))
  let old_id = match old.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  for i in 0..<2 {
    let _ = expect(box.put_fact("repo", "noise" + i.to_string(), "value"))
  }
  let next = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock the failure first",
      supersedes=old_id,
    ),
  )
  let new_id = match next.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = (old_id, new_id)
  box
}

///|
test "new decision supersedes old while why keeps both" {
  let box = make_superseded_box()
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions.length(), 2)
  assert_eq(context.decisions[0].id, "decision:d17")
  assert_eq(context.decisions[0].superseded_by, Some("decision:d20"))
  assert_eq(context.decisions[1].id, "decision:d20")
  assert_eq(context.decisions[1].supersedes, Some("decision:d17"))
  let current = match context.current_decision {
    Some(value) => value
    None => abort("missing current decision")
  }
  assert_eq(current.id, "decision:d20")
  assert_eq(current.choice, "add regression test")
  let explanation = expect(box.why("issue-42", "status"))
  let mut saw_old = false
  let mut saw_new = false
  for step in explanation.chain {
    if step.kind == "decision" && step.id == "decision:d17" {
      saw_old = true
    }
    if step.kind == "decision" && step.id == "decision:d20" {
      saw_new = true
    }
  }
  assert_true(saw_old)
  assert_true(saw_new)
}

///|
test "superseded decision survives export jsonl compaction and pack" {
  let box = make_superseded_box()
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let restored_context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(restored_context.decisions[0].superseded_by, Some("decision:d20"))
  assert_eq(restored_context.decisions[1].supersedes, Some("decision:d17"))
  let imported = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(
    expect(imported.context("agent:copy", "issue-42")).decisions[0].superseded_by,
    Some("decision:d20"),
  )
  let report = expect(box.compact())
  assert_eq(report.removed, 20)
  assert_eq(box.state_hash(), before_hash)
  let compacted_context = expect(box.context("agent:copy", "issue-42"))
  assert_eq(compacted_context.decisions.length(), 2)
  assert_eq(compacted_context.decisions[0].superseded_by, Some("decision:d20"))
  let compacted_why = expect(box.why("issue-42", "status"))
  let mut found = false
  for step in compacted_why.chain {
    if step.kind == "decision" && step.id == "decision:d17" {
      found = true
    }
  }
  assert_true(found)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  let compacted_imported = expect(compacted.context("agent:copy", "issue-42"))
  assert_eq(compacted_imported.decisions[1].supersedes, Some("decision:d17"))
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).decisions[0].superseded_by,
    Some("decision:d20"),
  )
}

///|
test "multiple superseding decisions form a chain" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(
    box.add_decision("how to fix", "test", "safer", supersedes=first_id),
  )
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let third = expect(
    box.add_decision("how to fix", "observe", "safest", supersedes=second_id),
  )
  let third_id = match third.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions.length(), 3)
  assert_eq(context.decisions[0].superseded_by, Some(second_id))
  assert_eq(context.decisions[1].superseded_by, Some(third_id))
  assert_eq(context.decisions[2].supersedes, Some(second_id))
  let current = match context.current_decision {
    Some(value) => value
    None => abort("missing current decision")
  }
  assert_eq(current.id, third_id)
}

///|
test "supersession merges across agents" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(planner.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  assert_eq(first_id, "decision:d1")
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let _ = expect(reviewer.put_fact("repo", "noise", "value"))
  let second = expect(
    reviewer.add_decision(
      "how to fix",
      "test first",
      "safer",
      supersedes=first_id,
    ),
  )
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let forward = expect(@loomdb.merge_to_box(planner, reviewer))
  let backward = expect(@loomdb.merge_to_box(reviewer, planner))
  for merged in [forward, backward] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    assert_eq(context.decisions.length(), 2)
    assert_eq(context.decisions[0].superseded_by, Some(second_id))
    let current = match context.current_decision {
      Some(value) => value
      None => abort("missing current decision")
    }
    assert_eq(current.id, second_id)
  }
}
