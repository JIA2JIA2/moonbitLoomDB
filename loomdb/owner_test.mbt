///|
test "owner sees the task actions while others do not" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let owner = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  let context = expect(box.context("agent:reviewer", "issue-42"))
  assert_eq(context.owner, Some("agent:reviewer"))
  let actions = expect(store.next("issue-42", "agent:reviewer"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].description, "write regression test for issue-42")
  assert_eq(actions[0].assignee, Some("agent:reviewer"))
  assert_true(actions[0].reason.contains("blocked"))
  let other = expect(store.next("issue-42", "agent:planner"))
  assert_eq(other.length(), 0)
  assert_eq(context.fields.length(), 2)
  let mut owner_event = ""
  for field in context.fields {
    if field.field == "owner" {
      owner_event = field.event_id
    }
  }
  assert_eq(owner_event, owner.id)
}

///|
test "owner sees open task actions" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  let actions = expect(store.next("issue-42", "agent:reviewer"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].description, "start work on issue-42")
  assert_eq(actions[0].assignee, Some("agent:reviewer"))
  assert_eq(expect(store.next("issue-42", "agent:planner")).length(), 0)
}

///|
test "unowned tasks are visible to any agent" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let actions = expect(box.next("agent:planner", "issue-42"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].assignee, None)
  let another = expect(box.next("agent:reviewer", "issue-42"))
  assert_eq(another.length(), 1)
  assert_eq(another[0].assignee, None)
}

///|
test "owner change moves action visibility" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let _ = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  assert_eq(expect(store.next("issue-42", "agent:reviewer")).length(), 1)
  let _ = expect(store.set_task("issue-42", "owner", "agent:planner"))
  assert_eq(expect(store.next("issue-42", "agent:reviewer")).length(), 0)
  let actions = expect(store.next("issue-42", "agent:planner"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].assignee, Some("agent:planner"))
}

///|
test "owner assignment merges with task state" {
  let state_box = expect(
    @loomdb.create_box("issue-42", agent_id="agent:planner"),
  )
  let _ = expect(state_box.set_task("issue-42", "status", "blocked"))
  let owner_box = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let _ = expect(owner_box.set_task("issue-42", "owner", "agent:reviewer"))
  let forward = expect(@loomdb.merge_to_box(state_box, owner_box))
  let backward = expect(@loomdb.merge_to_box(owner_box, state_box))
  for merged in [forward, backward] {
    assert_eq(
      expect(merged.context("agent:reviewer", "issue-42")).owner,
      Some("agent:reviewer"),
    )
    let actions = expect(merged.next("agent:reviewer", "issue-42"))
    assert_eq(actions.length(), 1)
    assert_eq(actions[0].assignee, Some("agent:reviewer"))
    assert_eq(expect(merged.next("agent:planner", "issue-42")).length(), 0)
  }
}

///|
test "owner assignment survives snapshot compaction and export" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let _ = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  let snapshot = expect(store.snapshot("issue-42"))
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).owner,
    Some("agent:reviewer"),
  )
  assert_eq(expect(restored.next("agent:reviewer", "issue-42")).length(), 1)
  assert_eq(expect(restored.next("agent:planner", "issue-42")).length(), 0)
  let _ = expect(store.compact("issue-42"))
  assert_eq(expect(box.next("agent:reviewer", "issue-42")).length(), 1)
  let imported = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(imported.context("agent:copy", "issue-42")).owner,
    Some("agent:reviewer"),
  )
  assert_eq(expect(imported.next("agent:reviewer", "issue-42")).length(), 1)
}

///|
test "owner assignment validates tasks and agent matching" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let missing = store.next("issue-404", "agent:planner").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let mismatch = box.next("agent:planner", "issue-43").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
  let _ = expect(store.set_task("issue-42", "owner", "agent:reviewer"))
  assert_eq(expect(box.next("", "issue-42")).length(), 0)
  assert_eq(expect(box.next("agent:Reviewer", "issue-42")).length(), 0)
}
