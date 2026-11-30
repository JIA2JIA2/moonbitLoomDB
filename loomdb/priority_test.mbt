///|
test "task priority is visible in context" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(store.set_task("issue-42", "priority", "P0"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.priority, Some("P0"))
  assert_eq(context.status, "open")
  let mut priority_event = ""
  let mut priority_value = ""
  for field in context.fields {
    if field.field == "priority" {
      priority_event = field.event_id
      priority_value = field.value
    }
  }
  assert_eq(priority_value, "P0")
  assert_eq(priority_event, event.id)
}

///|
test "task priority is optional and updateable" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).priority, None)
  let _ = expect(box.set_task("issue-42", "priority", "P0"))
  let second = expect(box.set_task("issue-42", "priority", "P1"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.priority, Some("P1"))
  assert_eq(context.fields.length(), 1)
  assert_eq(context.fields[0].event_id, second.id)
}

///|
test "task priority coexists with status owner and dependencies" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let _ = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  let _ = expect(store.set_task("issue-42", "priority", "P0"))
  let _ = expect(store.add_dep("issue-42", "observation:o23"))
  let context = expect(box.context("agent:reviewer", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.owner, Some("agent:reviewer"))
  assert_eq(context.priority, Some("P0"))
  assert_eq(context.fields.length(), 3)
  assert_eq(context.dependencies.length(), 1)
}

///|
test "task priority resolves across merge by lamport" {
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(low.set_task("issue-42", "priority", "P0"))
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(high.put_fact("repo", "noise", "value"))
  let winner = expect(high.set_task("issue-42", "priority", "P2"))
  let ab = expect(@loomdb.merge_to_box(low, high))
  let ba = expect(@loomdb.merge_to_box(high, low))
  for merged in [ab, ba] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    assert_eq(context.priority, Some("P2"))
    assert_eq(context.fields[0].event_id, winner.id)
  }
}

///|
test "task priority survives snapshot compaction and export" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "priority", "P0"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let before_hash = box.state_hash()
  let snapshot = expect(store.snapshot("issue-42"))
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).priority,
    Some("P0"),
  )
  let report = expect(store.compact("issue-42"))
  assert_eq(report.removed, 2)
  assert_eq(box.state_hash(), before_hash)
  assert_eq(expect(box.context("agent:copy", "issue-42")).priority, Some("P0"))
  let imported = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(imported.context("agent:copy", "issue-42")).priority,
    Some("P0"),
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).priority,
    Some("P0"),
  )
}

///|
test "task priority validates fields and task ids" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let empty_value = store.set_task("issue-42", "priority", " ").unwrap_err()
  assert_eq(empty_value.code(), "E_EMPTY_VALUE")
  let missing = store.set_task("issue-404", "priority", "P0").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let mismatch = box.set_task("issue-43", "priority", "P0").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
  assert_eq(expect(box.context("agent:planner", "issue-42")).priority, None)
}
