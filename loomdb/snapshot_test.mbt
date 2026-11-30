///|
test "snapshot at E12 captures state after twelfth event" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<12 {
    let _ = expect(
      box.put_fact("repo", "field" + i.to_string(), "value" + i.to_string()),
    )
  }
  let snapshot = expect(store.snapshot("issue-42", at="E12"))
  assert_eq(snapshot.task_id, "issue-42")
  assert_eq(snapshot.at, "agent:a#12")
  assert_eq(snapshot.position, 12)
  assert_eq(snapshot.event_count, 12)
  let expected = expect(box.at_event("agent:a#12"))
  assert_eq(snapshot.state_hash, expected.state_hash())
  assert_true(snapshot.content.has_prefix("LOOMDB1\n"))
  let mut event_lines = 0
  for line in snapshot.content.split("\n") {
    if line.has_prefix("event|") {
      event_lines = event_lines + 1
    }
  }
  assert_eq(event_lines, 12)
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  assert_eq(restored.event_count(), 12)
  assert_eq(restored.state_hash(), snapshot.state_hash)
}

///|
test "snapshot at event id matches at_event" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<6 {
    let _ = expect(box.put_fact("repo", "field" + i.to_string(), "value"))
  }
  let events = box.events()
  let target = events[4].id
  let cut = expect(box.at_event(target))
  let snapshot = expect(box.snapshot_at(target))
  assert_eq(snapshot.at, target)
  assert_eq(snapshot.position, 5)
  assert_eq(snapshot.event_count, 5)
  assert_eq(snapshot.state_hash, cut.state_hash())
  assert_eq(snapshot.content, cut.export_text())
  assert_eq(expect(snapshot.restore()).state_hash(), cut.state_hash())
}

///|
test "snapshot without at captures latest state" {
  let store = @loomdb.new_store()
  let box = expect(
    store.create_box("issue-42", template="bugfix", agent_id="agent:a"),
  )
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let snapshot = expect(store.snapshot("issue-42"))
  assert_eq(snapshot.at, "agent:a#2")
  assert_eq(snapshot.position, 2)
  assert_eq(snapshot.event_count, 2)
  assert_eq(snapshot.content, box.export_text())
  assert_eq(snapshot.state_hash, box.state_hash())
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  assert_eq(restored.template(), Some("bugfix"))
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "snapshot of empty box restores empty state" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42"))
  let snapshot = expect(store.snapshot("issue-42"))
  assert_eq(snapshot.at, "")
  assert_eq(snapshot.position, 0)
  assert_eq(snapshot.event_count, 0)
  assert_eq(snapshot.state_hash, "sha256:" + "0".repeat(64))
  let restored = expect(snapshot.restore())
  assert_eq(restored.event_count(), 0)
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "snapshot rejects unknown event points" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<3 {
    let _ = expect(box.put_fact("repo", "field" + i.to_string(), "value"))
  }
  let missing_task = store.snapshot("issue-404").unwrap_err()
  assert_eq(missing_task.code(), "E_TASK_NOT_FOUND")
  let too_far = store.snapshot("issue-42", at="E4").unwrap_err()
  assert_eq(too_far.code(), "E_UNKNOWN_EVENT")
  let zero = store.snapshot("issue-42", at="E0").unwrap_err()
  assert_eq(zero.code(), "E_UNKNOWN_EVENT")
  let missing_id = store.snapshot("issue-42", at="agent:a#99").unwrap_err()
  assert_eq(missing_id.code(), "E_UNKNOWN_EVENT")
}

///|
test "snapshot restore detects tampered state" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let snapshot = expect(box.snapshot_at("E1"))
  let fake : @loomdb.BoxSnapshot = {
    task_id: snapshot.task_id,
    at: snapshot.at,
    position: snapshot.position,
    event_count: snapshot.event_count,
    state_hash: "sha256:" + "0".repeat(64),
    content: snapshot.content,
  }
  let error = fake.restore().unwrap_err()
  assert_eq(error.code(), "E_IMPORT_FAILED")
  let empty_agent = snapshot.restore(agent_id="").unwrap_err()
  assert_eq(empty_agent.code(), "E_EMPTY_AGENT_ID")
}
