///|
test "history returns status changes in order" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let started = expect(store.set_task("issue-42", "status", "in_progress"))
  let blocked = expect(store.set_task("issue-42", "status", "blocked"))
  let changes = expect(store.history("issue-42", "status"))
  assert_eq(changes.length(), 2)
  assert_eq(changes[0].value, "in_progress")
  assert_eq(changes[0].event_id, started.id)
  assert_eq(changes[0].clock, 1)
  assert_eq(changes[0].author, "agent:planner")
  assert_eq(changes[1].value, "blocked")
  assert_eq(changes[1].event_id, blocked.id)
  assert_eq(changes[1].clock, 2)
  assert_eq(expect(box.history("issue-42", "status")).length(), 2)
}

///|
test "history filters by field and task" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.set_task("issue-42", "owner", "agent:reviewer"))
  let _ = expect(box.set_task("issue-42", "priority", "P0"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let status = expect(box.history("issue-42", "status"))
  assert_eq(status.length(), 2)
  assert_eq(status[0].value, "in_progress")
  assert_eq(status[1].value, "blocked")
  let owner = expect(box.history("issue-42", "owner"))
  assert_eq(owner.length(), 1)
  assert_eq(owner[0].value, "agent:reviewer")
  let missing = expect(box.history("issue-42", "unknown"))
  assert_eq(missing.length(), 0)
}

///|
test "history merges updates from multiple agents" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(planner.set_task("issue-42", "status", "in_progress"))
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let _ = expect(reviewer.put_fact("repo", "noise", "value"))
  let _ = expect(reviewer.set_task("issue-42", "status", "blocked"))
  let forward = expect(@loomdb.merge_to_box(planner, reviewer))
  let backward = expect(@loomdb.merge_to_box(reviewer, planner))
  for merged in [forward, backward] {
    let changes = expect(merged.history("issue-42", "status"))
    assert_eq(changes.length(), 2)
    assert_eq(changes[0].value, "in_progress")
    assert_eq(changes[0].author, "agent:planner")
    assert_eq(changes[1].value, "blocked")
    assert_eq(changes[1].author, "agent:reviewer")
  }
}

///|
test "history after compaction starts from the latest retained state" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "in_progress"))
  let blocked = expect(store.set_task("issue-42", "status", "blocked"))
  let _ = expect(store.compact("issue-42"))
  let compacted = expect(store.history("issue-42", "status"))
  assert_eq(compacted.length(), 1)
  assert_eq(compacted[0].value, "blocked")
  assert_eq(compacted[0].event_id, blocked.id)
  assert_eq(compacted[0].clock, 2)
  let reopened = expect(store.set_task("issue-42", "status", "open"))
  let changes = expect(store.history("issue-42", "status"))
  assert_eq(changes.length(), 2)
  assert_eq(changes[0].value, "blocked")
  assert_eq(changes[1].value, "open")
  assert_eq(changes[1].event_id, reopened.id)
  assert_eq(changes[1].author, "agent:planner")
}

///|
test "history survives snapshot export and fork" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "in_progress"))
  let blocked = expect(store.set_task("issue-42", "status", "blocked"))
  let snapshot = expect(store.snapshot("issue-42"))
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  let restored_history = expect(restored.history("issue-42", "status"))
  assert_eq(restored_history.length(), 2)
  assert_eq(restored_history[1].value, "blocked")
  let imported = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  let imported_history = expect(imported.history("issue-42", "status"))
  assert_eq(imported_history.length(), 2)
  assert_eq(imported_history[1].event_id, blocked.id)
  let forked = expect(box.fork("issue-43"))
  let fork_history = expect(forked.history("issue-43", "status"))
  assert_eq(fork_history.length(), 2)
  assert_eq(fork_history[0].value, "in_progress")
  assert_eq(fork_history[1].value, "blocked")
  assert_eq(
    forked.history("issue-42", "status").unwrap_err().code(),
    "E_TASK_MISMATCH",
  )
}

///|
test "history validates task and field" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let missing = store.history("issue-404", "status").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let mismatch = box.history("issue-43", "status").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
  let empty = box.history("issue-42", " ").unwrap_err()
  assert_eq(empty.code(), "E_EMPTY_FIELD")
  assert_eq(expect(box.history("issue-42", "status")).length(), 0)
}
