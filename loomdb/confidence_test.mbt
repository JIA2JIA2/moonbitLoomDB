///|
test "fact confidence is shown in context and explanations" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let event = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", confidence=0.9),
  )
  let confidence = match event.kind {
    FactSet(_, _, _, _, _, _, confidence) => confidence
    _ => abort("expected fact event")
  }
  assert_eq(confidence, Some(0.9))
  let fact = expect(box.context("agent:planner", "issue-42")).facts[0]
  assert_eq(fact.confidence, Some(0.9))
  assert_eq(fact.confidence_display, Some("90%"))
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_eq(why.confidence, Some(0.9))
  assert_eq(why.object, "pnpm")
}

///|
test "fact confidence is optional" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let fact = expect(box.context("agent:planner", "issue-42")).facts[0]
  assert_eq(fact.confidence, None)
  assert_eq(fact.confidence_display, None)
  assert_eq(expect(box.why_fact("repo:loombot", "buildTool")).confidence, None)
}

///|
test "fact confidence displays percent and sorts descending" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(box.put_fact("repo", "low", "0.2", confidence=0.2))
  let _ = expect(box.put_fact("repo", "high", "0.9", confidence=0.9))
  let _ = expect(box.put_fact("repo", "unknown", "none"))
  let _ = expect(box.put_fact("repo", "exact", "1.0", confidence=1.0))
  let sorted = expect(
    box.context("agent:planner", "issue-42", sort="confidence"),
  )
  assert_eq(sorted.sort, "confidence")
  assert_eq(sorted.facts.length(), 4)
  assert_eq(sorted.facts[0].predicate, "exact")
  assert_eq(sorted.facts[0].confidence_display, Some("100%"))
  assert_eq(sorted.facts[1].predicate, "high")
  assert_eq(sorted.facts[1].confidence_display, Some("90%"))
  assert_eq(sorted.facts[2].predicate, "low")
  assert_eq(sorted.facts[2].confidence_display, Some("20%"))
  assert_eq(sorted.facts[3].predicate, "unknown")
  assert_eq(sorted.facts[3].confidence_display, None)
  let key_order = expect(box.context("agent:planner", "issue-42"))
  assert_eq(key_order.sort, "key")
  assert_eq(key_order.facts[0].predicate, "low")
}

///|
test "fact confidence rounding is deterministic" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(box.put_fact("repo", "a", "x", confidence=0.955))
  let _ = expect(box.put_fact("repo", "b", "x", confidence=0.0))
  let context = expect(
    box.context("agent:planner", "issue-42", sort="confidence"),
  )
  assert_eq(context.facts[0].confidence_display, Some("96%"))
  assert_eq(context.facts[1].confidence_display, Some("0%"))
}

///|
test "fact confidence does not affect conflict resolution" {
  let confident = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(
    confident.put_fact("repo:loombot", "buildTool", "pnpm", confidence=0.9),
  )
  let newer = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(newer.put_fact("repo", "noise", "value"))
  let _ = expect(
    newer.put_fact("repo:loombot", "buildTool", "npm", confidence=0.1),
  )
  let ab = expect(@loomdb.merge_to_box(confident, newer))
  let ba = expect(@loomdb.merge_to_box(newer, confident))
  for merged in [ab, ba] {
    let why = expect(merged.why_fact("repo:loombot", "buildTool"))
    assert_eq(why.object, "npm")
    assert_eq(why.confidence, Some(0.1))
  }
}

///|
test "fact rewrite replaces confidence" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", confidence=0.9),
  )
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_eq(why.object, "npm")
  assert_eq(why.confidence, None)
}

///|
test "fact confidence survives persistence and compaction" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact(
      "repo:loombot",
      "buildTool",
      "pnpm",
      source="agent:planner",
      confidence=0.9,
    ),
  )
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  let restored_fact = expect(restored.context("agent:copy", "issue-42")).facts[0]
  assert_eq(restored_fact.confidence, Some(0.9))
  assert_eq(
    expect(restored.why_fact("repo:loombot", "buildTool")).confidence,
    Some(0.9),
  )
  let jsonl = box.export_events_jsonl()
  assert_true(jsonl.contains("\"confidence\":0.9"))
  let imported = expect(
    @loomdb.import_events_jsonl(jsonl, "issue-42", agent_id="agent:copy"),
  )
  assert_eq(
    expect(imported.context("agent:copy", "issue-42")).facts[0].confidence,
    Some(0.9),
  )
  let report = expect(box.compact())
  assert_eq(report.removed, 1)
  assert_eq(
    expect(box.why_fact("repo:loombot", "buildTool")).confidence,
    Some(0.9),
  )
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(compacted.why_fact("repo:loombot", "buildTool")).confidence,
    Some(0.9),
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).facts[0].confidence,
    Some(0.9),
  )
}

///|
test "retracted fact keeps confidence in history" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", confidence=0.9),
  )
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_true(why.retracted)
  assert_eq(why.confidence, Some(0.9))
}

///|
test "fact confidence and sort validate input" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let negative = box.put_fact("repo", "a", "x", confidence=-0.01).unwrap_err()
  assert_eq(negative.code(), "E_INVALID_CONFIDENCE")
  let too_high = box.put_fact("repo", "a", "x", confidence=1.01).unwrap_err()
  assert_eq(too_high.code(), "E_INVALID_CONFIDENCE")
  let bad_sort = box
    .context("agent:planner", "issue-42", sort="name")
    .unwrap_err()
  assert_eq(bad_sort.code(), "E_INVALID_SORT")
}

///|
test "store writes confidence and selected sort" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(store.put_fact("issue-42", "repo", "low", "x", confidence=0.1))
  let _ = expect(
    store.put_fact("issue-42", "repo", "high", "x", confidence=0.95),
  )
  let context = expect(
    box.context("agent:planner", "issue-42", sort="confidence"),
  )
  assert_eq(context.facts[0].predicate, "high")
  assert_eq(context.facts[0].confidence_display, Some("95%"))
  assert_eq(context.facts[1].predicate, "low")
}
