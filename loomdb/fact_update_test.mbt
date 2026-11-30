///|
test "rewriting a fact with a higher lamport makes the new value current" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let second = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  assert_eq(first.clock, 1)
  assert_eq(second.clock, 2)
  assert_true(second.clock > first.clock)
  assert_eq(box.event_count(), 2)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "npm")
  assert_eq(context.facts[0].event_id, second.id)
  let history = expect(box.snapshot_at("E1"))
  let history_box = expect(history.restore())
  let history_context = expect(history_box.context("agent:copy", "issue-42"))
  assert_eq(history_context.facts[0].object, "pnpm")
}

///|
test "higher lamport fact wins regardless of merge order" {
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let low_event = expect(low.put_fact("repo:loombot", "buildTool", "pnpm"))
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  for i in 0..<4 {
    let _ = expect(high.put_fact("repo", "noise" + i.to_string(), "value"))
  }
  let high_event = expect(high.put_fact("repo:loombot", "buildTool", "npm"))
  assert_eq(low_event.clock, 1)
  assert_eq(high_event.clock, 5)
  let ab = expect(@loomdb.merge_to_box(low, high))
  let ba = expect(@loomdb.merge_to_box(high, low))
  for merged in [ab, ba] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    assert_eq(context.facts.length(), 5)
    let mut build_tool : @loomdb.FactView? = None
    for fact in context.facts {
      if fact.subject == "repo:loombot" && fact.predicate == "buildTool" {
        build_tool = Some(fact)
      }
    }
    let current = match build_tool {
      Some(value) => value
      None => abort("missing buildTool fact")
    }
    assert_eq(current.object, "npm")
    assert_eq(current.event_id, high_event.id)
  }
}

///|
test "lower lamport fact cannot override a newer value" {
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<4 {
    let _ = expect(high.put_fact("repo", "noise" + i.to_string(), "value"))
  }
  let high_event = expect(high.put_fact("repo:loombot", "buildTool", "npm"))
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let low_event = expect(low.put_fact("repo:loombot", "buildTool", "pnpm"))
  assert_eq(high_event.clock, 5)
  assert_eq(low_event.clock, 1)
  let ab = expect(@loomdb.merge_to_box(high, low))
  let ba = expect(@loomdb.merge_to_box(low, high))
  for merged in [ab, ba] {
    let fields = expect(merged.context("agent:observer", "issue-42")).facts
    let mut value = ""
    for fact in fields {
      if fact.subject == "repo:loombot" && fact.predicate == "buildTool" {
        value = fact.object
      }
    }
    assert_eq(value, "npm")
  }
}

///|
test "same lamport fact uses deterministic author tie break" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let a_event = expect(a.put_fact("repo:loombot", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let b_event = expect(b.put_fact("repo:loombot", "buildTool", "npm"))
  assert_eq(a_event.clock, b_event.clock)
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  for merged in [ab, ba] {
    let fact = expect(merged.context("agent:observer", "issue-42")).facts[0]
    assert_eq(fact.object, "npm")
    assert_eq(fact.event_id, b_event.id)
  }
}

///|
test "fact rewrite survives compaction and snapshot restore" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let second = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let report = expect(box.compact(at="E1"))
  assert_eq(report.removed, 1)
  assert_eq(box.stored_event_count(), 1)
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).facts[0].object,
    "npm",
  )
  let restored = expect(box.snapshot_at("E2").unwrap().restore())
  assert_eq(restored.state_hash(), box.state_hash())
  let fact = expect(restored.context("agent:copy", "issue-42")).facts[0]
  assert_eq(fact.object, "npm")
  assert_eq(fact.event_id, second.id)
}

///|
test "fact rewrite keeps unrelated keys untouched" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo:loombot", "testCommand", "pnpm test"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 2)
  assert_eq(context.facts[0].predicate, "buildTool")
  assert_eq(context.facts[0].object, "npm")
  assert_eq(context.facts[1].predicate, "testCommand")
  assert_eq(context.facts[1].object, "pnpm test")
}
