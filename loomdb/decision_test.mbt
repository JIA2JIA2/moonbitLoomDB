///|
test "add decision records question choice and rationale" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  for i in 0..<16 {
    let _ = expect(box.put_fact("repo", "f" + i.to_string(), "value"))
  }
  let event = expect(
    box.add_decision(
      "how to fix", "add regression test", "lock the failure first",
    ),
  )
  assert_eq(event.clock, 17)
  let id = match event.kind {
    DecisionAdded(id, question, choice, rationale, supersedes) => {
      assert_eq(id, "decision:d17")
      assert_eq(question, "how to fix")
      assert_eq(choice, "add regression test")
      assert_eq(rationale, "lock the failure first")
      assert_eq(supersedes, None)
      id
    }
    _ => abort("expected decision event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions.length(), 1)
  assert_eq(context.decisions[0].id, id)
  assert_eq(context.decisions[0].question, "how to fix")
  assert_eq(context.decisions[0].choice, "add regression test")
  let current = match context.current_decision {
    Some(value) => value
    None => abort("missing current decision")
  }
  assert_eq(current.id, "decision:d17")
  assert_eq(current.choice, "add regression test")
}

///|
test "store add decision returns a qualified id" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    store.add_decision(
      "issue-42", "how to fix", "add regression test", "tests first",
    ),
  )
  let id = match event.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  assert_eq(id, "decision:d1")
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).decisions[0].id,
    "decision:d1",
  )
}

///|
test "superseding decision keeps history and updates current" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(
    box.add_decision("how to fix", "patch directly", "fastest"),
  )
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock the failure first",
      supersedes=first_id,
    ),
  )
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.decisions.length(), 2)
  assert_eq(context.decisions[0].superseded_by, Some(second_id))
  assert_eq(context.decisions[1].supersedes, Some(first_id))
  let current = match context.current_decision {
    Some(value) => value
    None => abort("missing current decision")
  }
  assert_eq(current.id, second_id)
  assert_eq(current.choice, "add regression test")
}

///|
test "decisions merge in clock order" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let first = expect(a.add_decision("q1", "choice-a", "why-a"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo", "noise", "value"))
  let second = expect(b.add_decision("q2", "choice-b", "why-b"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  for merged in [ab, ba] {
    let decisions = expect(merged.context("agent:observer", "issue-42")).decisions
    assert_eq(decisions.length(), 2)
    let first_id = match first.kind {
      DecisionAdded(id, _, _, _, _) => id
      _ => abort("expected decision event")
    }
    let second_id = match second.kind {
      DecisionAdded(id, _, _, _, _) => id
      _ => abort("expected decision event")
    }
    assert_eq(decisions[0].id, first_id)
    assert_eq(decisions[1].id, second_id)
    assert_eq(decisions[1].choice, "choice-b")
  }
}

///|
test "decisions survive export import compaction and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    box.add_decision(
      "how to fix", "add regression test", "lock the failure first",
    ),
  )
  let id = match event.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).decisions[0].id,
    id,
  )
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(expect(jsonl.context("agent:copy", "issue-42")).decisions[0].id, id)
  let report = expect(box.compact())
  assert_eq(report.removed, 1)
  assert_eq(box.state_hash(), before_hash)
  assert_eq(expect(box.context("agent:copy", "issue-42")).decisions[0].id, id)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(compacted.context("agent:copy", "issue-42")).decisions[0].id,
    id,
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).decisions[0].id,
    id,
  )
}

///|
test "add decision validates question and choice" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let empty_question = box.add_decision("", "choice", "why").unwrap_err()
  assert_eq(empty_question.code(), "E_EMPTY_QUESTION")
  let empty_choice = box.add_decision("question", " ", "why").unwrap_err()
  assert_eq(empty_choice.code(), "E_EMPTY_CHOICE")
  let missing = store
    .add_decision("issue-404", "question", "choice", "why")
    .unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).decisions.length(),
    0,
  )
  assert_true(
    expect(box.context("agent:planner", "issue-42")).current_decision is None,
  )
}
