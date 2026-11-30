///|
test "decision rationale appears in why" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let event = expect(
    box.add_decision(
      "how to fix", "add regression test", "avoid hiding the bug",
    ),
  )
  let id = match event.kind {
    DecisionAdded(id, question, choice, rationale, _) => {
      assert_eq(question, "how to fix")
      assert_eq(choice, "add regression test")
      assert_eq(rationale, "avoid hiding the bug")
      id
    }
    _ => abort("expected decision event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions[0].rationale, "avoid hiding the bug")
  let explanation = expect(box.why("issue-42", "status"))
  let mut found = false
  for step in explanation.chain {
    if step.kind == "decision" && step.id == id {
      found = true
      assert_eq(step.rationale, Some("avoid hiding the bug"))
      assert_true(step.text.contains("avoid hiding the bug"))
    }
  }
  assert_true(found)
}

///|
test "empty rationale is omitted from why" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let event = expect(box.add_decision("how to fix", "patch", ""))
  let id = match event.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let explanation = expect(box.why("issue-42", "status"))
  for step in explanation.chain {
    if step.id == id {
      assert_eq(step.rationale, None)
      assert_false(step.text.contains("reason:"))
    }
  }
}

///|
test "superseded decisions keep their own rationales" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let first = expect(box.add_decision("how to fix", "patch", "fast but risky"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "avoid hiding the bug",
      supersedes=first_id,
    ),
  )
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let explanation = expect(box.why("issue-42", "status"))
  let mut first_seen = false
  let mut second_seen = false
  for step in explanation.chain {
    if step.id == first_id {
      first_seen = true
      assert_eq(step.rationale, Some("fast but risky"))
    }
    if step.id == second_id {
      second_seen = true
      assert_eq(step.rationale, Some("avoid hiding the bug"))
    }
  }
  assert_true(first_seen)
  assert_true(second_seen)
}

///|
test "decision rationale survives export compaction and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let event = expect(
    box.add_decision(
      "how to fix", "add regression test", "avoid hiding the bug",
    ),
  )
  let id = match event.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  let restored_explanation = expect(restored.why("issue-42", "status"))
  let mut restored_found = false
  for step in restored_explanation.chain {
    if step.id == id {
      restored_found = true
      assert_eq(step.rationale, Some("avoid hiding the bug"))
    }
  }
  assert_true(restored_found)
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  let jsonl_explanation = expect(jsonl.why("issue-42", "status"))
  let mut jsonl_found = false
  for step in jsonl_explanation.chain {
    if step.id == id {
      jsonl_found = true
      assert_eq(step.rationale, Some("avoid hiding the bug"))
    }
  }
  assert_true(jsonl_found)
  let _ = expect(box.compact())
  let compacted_explanation = expect(box.why("issue-42", "status"))
  let mut compacted_found = false
  for step in compacted_explanation.chain {
    if step.id == id {
      compacted_found = true
      assert_eq(step.rationale, Some("avoid hiding the bug"))
      assert_true(step.text.contains("avoid hiding the bug"))
    }
  }
  assert_true(compacted_found)
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  let unpacked_explanation = expect(unpacked.why("issue-42", "status"))
  let mut unpacked_found = false
  for step in unpacked_explanation.chain {
    if step.id == id {
      unpacked_found = true
      assert_eq(step.rationale, Some("avoid hiding the bug"))
    }
  }
  assert_true(unpacked_found)
}
