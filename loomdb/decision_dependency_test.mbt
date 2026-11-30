///|
test "decision dependency appears in explanation chain" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  for i in 0..<15 {
    let _ = expect(box.put_fact("repo", "f" + i.to_string(), "value"))
  }
  let event = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "avoid hiding the bug",
      depends_on=["o23"],
    ),
  )
  let id = match event.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  assert_eq(id, "decision:d17")
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions[0].depends_on, ["o23"])
  let explanation = expect(box.why("issue-42", "status"))
  let mut decision_seen = false
  let mut dependency_seen = false
  for step in explanation.chain {
    if step.kind == "decision" && step.id == "decision:d17" {
      decision_seen = true
      assert_true(step.text.contains("depends on: o23"))
    }
    if step.kind == "dependency" && step.id == "o23" {
      dependency_seen = true
      assert_eq(step.text, "decision:d17 -> o23")
    }
  }
  assert_true(decision_seen)
  assert_true(dependency_seen)
}

///|
test "decision can depend on observations and facts" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let observation = expect(
    box.add_observation("pnpm test", "failed", "3 failed", task_id="issue-42"),
  )
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let decision = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "avoid hiding the bug",
      depends_on=["observation:" + observation_id, "fact:repo#buildTool"],
    ),
  )
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions[0].depends_on, [
    "observation:" + observation_id,
    "fact:repo#buildTool",
  ])
  let explanation = expect(box.why("issue-42", "status"))
  let mut observation_seen = false
  let mut fact_seen = false
  for step in explanation.chain {
    if step.kind == "dependency" && step.id == "observation:" + observation_id {
      observation_seen = true
      assert_eq(step.text, decision_id + " -> observation:" + observation_id)
    }
    if step.kind == "dependency" && step.id == "fact:repo#buildTool" {
      fact_seen = true
    }
  }
  assert_true(observation_seen)
  assert_true(fact_seen)
}

///|
test "link decision to a dependency after creation" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let decision = expect(box.add_decision("how to fix", "test", "why"))
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let event = expect(
    store.link_decision("issue-42", decision_id, "observation:o1"),
  )
  let kind = match event.kind {
    DecisionDepends(id, dependency) => {
      assert_eq(id, decision_id)
      assert_eq(dependency, "observation:o1")
      "ddep"
    }
    _ => abort("expected decision dependency event")
  }
  assert_eq(kind, "ddep")
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).decisions[0].depends_on,
    ["observation:o1"],
  )
  let explanation = expect(box.why("issue-42", "status"))
  let mut found = false
  for step in explanation.chain {
    if step.kind == "dependency" && step.id == "observation:o1" {
      found = true
    }
  }
  assert_true(found)
  let missing = store
    .link_decision("issue-42", "decision:d99", "o1")
    .unwrap_err()
  assert_eq(missing.code(), "E_DECISION_NOT_FOUND")
  let empty = store.link_decision("issue-42", decision_id, " ").unwrap_err()
  assert_eq(empty.code(), "E_EMPTY_DEPENDENCY")
  let missing_task = store
    .link_decision("issue-404", decision_id, "o1")
    .unwrap_err()
  assert_eq(missing_task.code(), "E_TASK_NOT_FOUND")
}

///|
test "decision dependency validates input" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let empty = box.add_decision("q", "c", "r", depends_on=[""]).unwrap_err()
  assert_eq(empty.code(), "E_EMPTY_DEPENDENCY")
  assert_eq(box.event_count(), 0)
}

///|
test "decision dependencies survive persistence and compaction" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let decision = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "avoid hiding the bug",
      depends_on=["observation:o23"],
    ),
  )
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).decisions[0].depends_on,
    ["observation:o23"],
  )
  let restored_why = expect(restored.why("issue-42", "status"))
  let mut restored_found = false
  for step in restored_why.chain {
    if step.kind == "dependency" && step.id == "observation:o23" {
      restored_found = true
      assert_eq(step.text, decision_id + " -> observation:o23")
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
  assert_eq(
    expect(jsonl.context("agent:copy", "issue-42")).decisions[0].depends_on,
    ["observation:o23"],
  )
  let report = expect(box.compact())
  assert_eq(report.removed, 3)
  assert_eq(box.state_hash(), before_hash)
  let compacted_why = expect(box.why("issue-42", "status"))
  let mut compacted_found = false
  for step in compacted_why.chain {
    if step.kind == "dependency" && step.id == "observation:o23" {
      compacted_found = true
    }
  }
  assert_true(compacted_found)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(compacted.context("agent:copy", "issue-42")).decisions[0].depends_on,
    ["observation:o23"],
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).decisions[0].depends_on,
    ["observation:o23"],
  )
}

///|
test "decision dependencies merge across agents" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(
    a.add_decision("q1", "c1", "r1", depends_on=["observation:o1"]),
  )
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo", "noise", "value"))
  let _ = expect(
    b.add_decision("q2", "c2", "r2", depends_on=["fact:repo#buildTool"]),
  )
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  for merged in [ab, ba] {
    let decisions = expect(merged.context("agent:observer", "issue-42")).decisions
    assert_eq(decisions.length(), 2)
    assert_eq(decisions[0].depends_on, ["observation:o1"])
    assert_eq(decisions[1].depends_on, ["fact:repo#buildTool"])
  }
}
