///|
test "fact source appears in context and why_fact" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let event = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", source="agent:planner"),
  )
  let source = match event.kind {
    FactSet(_, _, _, _, _, source, _) => source
    _ => abort("expected fact event")
  }
  assert_eq(source, Some("agent:planner"))
  let fact = expect(box.context("agent:planner", "issue-42")).facts[0]
  assert_eq(fact.source, Some("agent:planner"))
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_eq(why.source, Some("agent:planner"))
  assert_eq(why.object, "pnpm")
  assert_eq(why.event_id, event.id)
  assert_false(why.retracted)
}

///|
test "fact source defaults to the writing agent" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(
    box.put_fact("repo:loombot", "testCommand", "pnpm test", source="   "),
  )
  let why_build = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_eq(why_build.source, Some("agent:writer"))
  let why_test = expect(box.why_fact("repo:loombot", "testCommand"))
  assert_eq(why_test.source, Some("agent:writer"))
}

///|
test "fact rewrite replaces source" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", source="tool:scanner"),
  )
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "npm", source="agent:planner"),
  )
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_eq(why.object, "npm")
  assert_eq(why.source, Some("agent:planner"))
}

///|
test "fact source follows merge conflict resolution" {
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(
    low.put_fact("repo:loombot", "buildTool", "pnpm", source="agent:a"),
  )
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(high.put_fact("repo", "noise", "value"))
  let _ = expect(
    high.put_fact("repo:loombot", "buildTool", "npm", source="agent:b"),
  )
  let ab = expect(@loomdb.merge_to_box(low, high))
  let ba = expect(@loomdb.merge_to_box(high, low))
  for merged in [ab, ba] {
    let why = expect(merged.why_fact("repo:loombot", "buildTool"))
    assert_eq(why.object, "npm")
    assert_eq(why.source, Some("agent:b"))
  }
}

///|
test "fact source survives export import jsonl and compaction" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let source = "tool:a|b%c\nline"
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm", source~))
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(restored.why_fact("repo:loombot", "buildTool")).source,
    Some(source),
  )
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(
    expect(jsonl.why_fact("repo:loombot", "buildTool")).source,
    Some(source),
  )
  let _ = expect(box.compact())
  assert_eq(
    expect(box.why_fact("repo:loombot", "buildTool")).source,
    Some(source),
  )
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(compacted.why_fact("repo:loombot", "buildTool")).source,
    Some(source),
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.why_fact("repo:loombot", "buildTool")).source,
    Some(source),
  )
}

///|
test "retracted fact keeps its original source in history" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", source="agent:planner"),
  )
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 0)
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_true(why.retracted)
  assert_eq(why.source, Some("agent:planner"))
}

///|
test "fact source works with validity and store writes" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    store.put_fact(
      "issue-42",
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_from="2026-11-01",
      valid_to="2026-12-01",
      source="agent:planner",
    ),
  )
  let _ = expect(store.set_now("issue-42", "2026-11-15"))
  let fact = expect(box.context("agent:planner", "issue-42")).facts[0]
  assert_eq(fact.source, Some("agent:planner"))
  assert_eq(fact.valid_from, Some("2026-11-01"))
  assert_eq(fact.valid_to, Some("2026-12-01"))
  let why = expect(box.why_fact("repo:loombot", "buildTool"))
  assert_eq(why.source, Some("agent:planner"))
  assert_eq(why.valid_to, Some("2026-12-01"))
}

///|
test "why_fact reports missing facts and validates keys" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let missing = box.why_fact("repo:loombot", "buildTool").unwrap_err()
  assert_eq(missing.code(), "E_FACT_NOT_FOUND")
  let empty_subject = box.why_fact("", "buildTool").unwrap_err()
  assert_eq(empty_subject.code(), "E_EMPTY_SUBJECT")
  let empty_predicate = box.why_fact("repo:loombot", " ").unwrap_err()
  assert_eq(empty_predicate.code(), "E_EMPTY_PREDICATE")
}
