///|
test "set task status is visible in context" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(store.set_task("issue-42", "status", "blocked"))
  assert_eq(event.id, "agent:planner#1")
  assert_eq(event.clock, 1)
  assert_eq(event.author, "agent:planner")
  let kind = match event.kind {
    TaskFieldSet(task_id, field, value) => {
      assert_eq(task_id, "issue-42")
      assert_eq(field, "status")
      assert_eq(value, "blocked")
      "task"
    }
    _ => abort("expected task field event")
  }
  assert_eq(kind, "task")
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.fields.length(), 1)
  assert_eq(context.fields[0].field, "status")
  assert_eq(context.fields[0].value, "blocked")
  assert_eq(context.fields[0].event_id, event.id)
}

///|
test "set task status overwrites the previous value" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let second = expect(box.set_task("issue-42", "status", "open"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.status, "open")
  assert_eq(context.fields.length(), 1)
  assert_eq(context.fields[0].value, "open")
  assert_eq(context.fields[0].event_id, second.id)
  assert_eq(box.event_count(), 2)
}

///|
test "set task keeps independent fields" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let owner = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  let status = expect(store.set_task("issue-42", "status", "blocked"))
  let context = expect(box.context("agent:reviewer", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.owner, Some("agent:reviewer"))
  assert_eq(context.fields.length(), 2)
  assert_eq(context.fields[0].field, "owner")
  assert_eq(context.fields[0].event_id, owner.id)
  assert_eq(context.fields[1].field, "status")
  assert_eq(context.fields[1].event_id, status.id)
}

///|
test "set task status resolves across merge by lamport" {
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(low.set_task("issue-42", "status", "blocked"))
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(high.put_fact("repo", "noise", "value"))
  let winner = expect(high.set_task("issue-42", "status", "open"))
  let ab = expect(@loomdb.merge_to_box(low, high))
  let ba = expect(@loomdb.merge_to_box(high, low))
  for merged in [ab, ba] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    assert_eq(context.status, "open")
    assert_eq(context.fields[0].event_id, winner.id)
  }
}

///|
test "set task status survives snapshot and compaction" {
  let store = @loomdb.new_store()
  let box = expect(
    store.create_box("issue-42", template="bugfix", agent_id="agent:planner"),
  )
  let _ = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let before_hash = box.state_hash()
  let snapshot = expect(store.snapshot("issue-42", at="E2"))
  assert_eq(snapshot.state_hash, before_hash)
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).status,
    "blocked",
  )
  let report = expect(store.compact("issue-42"))
  assert_eq(report.removed, 2)
  assert_eq(box.state_hash(), before_hash)
  let context = expect(box.context("agent:copy", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.owner, Some("agent:reviewer"))
  assert_eq(context.template, Some("bugfix"))
  let imported = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(imported.context("agent:copy", "issue-42")).status,
    "blocked",
  )
}

///|
test "set task validates fields values and task ids" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let empty_field = store.set_task("issue-42", "", "blocked").unwrap_err()
  assert_eq(empty_field.code(), "E_EMPTY_FIELD")
  let empty_value = store.set_task("issue-42", "status", " ").unwrap_err()
  assert_eq(empty_value.code(), "E_EMPTY_VALUE")
  let missing = store.set_task("issue-404", "status", "blocked").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let mismatch = box.set_task("issue-43", "status", "blocked").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
  assert_eq(expect(box.context("agent:planner", "issue-42")).status, "open")
}
