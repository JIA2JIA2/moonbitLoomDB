///|
test "retract fact hides it from default context" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    store.put_fact("issue-42", "repo:loombot", "buildTool", "pnpm"),
  )
  let before_hash = box.state_hash()
  let event = expect(
    store.retract_fact("issue-42", "repo:loombot", "buildTool"),
  )
  assert_eq(event.clock, 2)
  let kind = match event.kind {
    FactRetracted(subject, predicate) => {
      assert_eq(subject, "repo:loombot")
      assert_eq(predicate, "buildTool")
      "retract"
    }
    _ => abort("expected retract event")
  }
  assert_eq(kind, "retract")
  assert_eq(box.event_count(), 2)
  assert_true(box.state_hash() != before_hash)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 0)
  let history = expect(box.snapshot_at("E1"))
  let history_context = expect(
    expect(history.restore()).context("agent:copy", "issue-42"),
  )
  assert_eq(history_context.facts.length(), 1)
  assert_eq(history_context.facts[0].object, "pnpm")
}

///|
test "retract fact can be overwritten by a newer write" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 0)
  let restored = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "npm")
  assert_eq(context.facts[0].event_id, restored.id)
}

///|
test "retract fact only affects the matching key" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo:loombot", "testCommand", "pnpm test"))
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].predicate, "testCommand")
  assert_eq(context.facts[0].object, "pnpm test")
}

///|
test "higher lamport retract wins regardless of merge order" {
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(low.put_fact("repo:loombot", "buildTool", "pnpm"))
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  for i in 0..<4 {
    let _ = expect(high.put_fact("repo", "noise" + i.to_string(), "value"))
  }
  let event = expect(high.retract_fact("repo:loombot", "buildTool"))
  assert_eq(event.clock, 5)
  let ab = expect(@loomdb.merge_to_box(low, high))
  let ba = expect(@loomdb.merge_to_box(high, low))
  for merged in [ab, ba] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    assert_eq(context.facts.length(), 4)
    for fact in context.facts {
      assert_true(fact.predicate != "buildTool")
    }
  }
}

///|
test "lower lamport retract cannot hide a newer fact" {
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<4 {
    let _ = expect(high.put_fact("repo", "noise" + i.to_string(), "value"))
  }
  let event = expect(high.put_fact("repo:loombot", "buildTool", "npm"))
  assert_eq(event.clock, 5)
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(low.retract_fact("repo:loombot", "buildTool"))
  let ab = expect(@loomdb.merge_to_box(high, low))
  let ba = expect(@loomdb.merge_to_box(low, high))
  for merged in [ab, ba] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    let mut current = ""
    for fact in context.facts {
      if fact.subject == "repo:loombot" && fact.predicate == "buildTool" {
        current = fact.object
      }
    }
    assert_eq(current, "npm")
  }
}

///|
test "same lamport retract uses deterministic author tie break" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo:loombot", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.retract_fact("repo:loombot", "buildTool"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  for merged in [ab, ba] {
    assert_eq(
      expect(merged.context("agent:observer", "issue-42")).facts.length(),
      0,
    )
  }
}

///|
test "retract fact is idempotent and works for missing facts" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.retract_fact("repo:loombot", "buildTool"))
  let second = expect(box.retract_fact("repo:loombot", "buildTool"))
  assert_true(second.clock > first.clock)
  assert_eq(box.event_count(), 2)
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 0)
}

///|
test "retract fact survives export import and jsonl import" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  let _ = expect(box.put_fact("repo:loombot", "testCommand", "pnpm test"))
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(restored.event_count(), 3)
  let context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].predicate, "testCommand")
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(expect(jsonl.context("agent:copy", "issue-42")).facts.length(), 1)
}

///|
test "retract fact survives compaction and loombox round trip" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  let _ = expect(box.put_fact("repo:loombot", "testCommand", "pnpm test"))
  let before_hash = box.state_hash()
  let report = expect(box.compact())
  assert_eq(report.removed, 3)
  assert_eq(box.stored_event_count(), 0)
  assert_eq(box.state_hash(), before_hash)
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 1)
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).facts.length(),
    1,
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(unpacked.state_hash(), before_hash)
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).facts.length(),
    1,
  )
}

///|
test "retract fact validates inputs and missing boxes" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let empty_subject = store
    .retract_fact("issue-42", "", "buildTool")
    .unwrap_err()
  assert_eq(empty_subject.code(), "E_EMPTY_SUBJECT")
  let empty_predicate = store
    .retract_fact("issue-42", "repo:loombot", "")
    .unwrap_err()
  assert_eq(empty_predicate.code(), "E_EMPTY_PREDICATE")
  let missing = store
    .retract_fact("issue-404", "repo:loombot", "buildTool")
    .unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}
