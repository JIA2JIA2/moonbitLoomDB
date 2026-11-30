///|
test "put fact records subject predicate object in context" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    store.put_fact("issue-42", "repo:loombot", "buildTool", "pnpm"),
  )
  assert_eq(event.id, "agent:planner#1")
  assert_eq(event.clock, 1)
  assert_eq(event.author, "agent:planner")
  let kind = match event.kind {
    FactSet(subject, predicate, object, _, _, _, _) => {
      assert_eq(subject, "repo:loombot")
      assert_eq(predicate, "buildTool")
      assert_eq(object, "pnpm")
      "fact"
    }
    _ => abort("expected fact event")
  }
  assert_eq(kind, "fact")
  assert_eq(box.event_count(), 1)
  assert_true(box.state_hash() != "sha256:" + "0".repeat(64))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].subject, "repo:loombot")
  assert_eq(context.facts[0].predicate, "buildTool")
  assert_eq(context.facts[0].object, "pnpm")
  assert_eq(context.facts[0].event_id, event.id)
}

///|
test "put fact updates the value for the same subject and predicate" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let second = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  assert_eq(box.event_count(), 2)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "pnpm")
  assert_true(context.facts[0].event_id != first.id)
  assert_eq(context.facts[0].event_id, second.id)
}

///|
test "put fact keeps facts from different predicates" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo:loombot", "testCommand", "pnpm test"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 2)
  assert_eq(context.facts[0].predicate, "buildTool")
  assert_eq(context.facts[1].predicate, "testCommand")
}

///|
test "put fact rejects blank fields and missing boxes" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let empty_subject = store
    .put_fact("issue-42", "", "buildTool", "pnpm")
    .unwrap_err()
  assert_eq(empty_subject.code(), "E_EMPTY_SUBJECT")
  let empty_predicate = store
    .put_fact("issue-42", "repo:loombot", " ", "pnpm")
    .unwrap_err()
  assert_eq(empty_predicate.code(), "E_EMPTY_PREDICATE")
  let empty_object = store
    .put_fact("issue-42", "repo:loombot", "buildTool", "")
    .unwrap_err()
  assert_eq(empty_object.code(), "E_EMPTY_OBJECT")
  let missing = store
    .put_fact("issue-404", "repo:loombot", "buildTool", "pnpm")
    .unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}

///|
test "put fact survives snapshot and compaction" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    store.put_fact("issue-42", "repo:loombot", "buildTool", "pnpm"),
  )
  let before_hash = box.state_hash()
  let _ = expect(store.compact("issue-42"))
  assert_eq(box.state_hash(), before_hash)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "pnpm")
  let restored = expect(@loomdb.restore_snapshot(box.snapshot(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).facts[0].subject,
    "repo:loombot",
  )
}
