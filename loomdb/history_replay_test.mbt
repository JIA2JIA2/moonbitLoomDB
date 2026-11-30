///|
test "event log lists sorted events" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let events = box.events()
  assert_eq(events.length(), 4)
  assert_eq(events[0].clock, 1)
  assert_eq(events[1].clock, 2)
  assert_eq(events[2].clock, 3)
  assert_eq(events[3].clock, 4)
  assert_eq(box.event_count(), 4)
}

///|
test "replay rebuilds the same state from the event log" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let replayed = expect(box.replay(box.events()))
  assert_eq(replayed.state_hash(), box.state_hash())
  assert_eq(replayed.event_count(), box.event_count())
  assert_eq(
    expect(replayed.context("agent:planner", "issue-42")).status,
    "blocked",
  )
  assert_eq(box.replay([]).unwrap().event_count(), 0)
}

///|
test "history context accepts event positions and event ids" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let at_two = expect(box.context("agent:planner", "issue-42", as_of="E2"))
  assert_eq(at_two.status, "in_progress")
  assert_eq(at_two.facts.length(), 1)
  let at_event = expect(
    box.context("agent:planner", "issue-42", as_of=first.id),
  )
  assert_eq(at_event.status, "in_progress")
  let current = expect(box.context("agent:planner", "issue-42"))
  assert_eq(current.status, "blocked")
  assert_eq(
    box.context("agent:planner", "issue-42", as_of="E99").unwrap_err().code(),
    "E_UNKNOWN_EVENT",
  )
}

///|
test "replay step and snapshot restore match the state hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let snapshot = expect(box.snapshot_at("E3"))
  let step = expect(box.replay_step(3))
  assert_eq(step.state_hash(), snapshot.state_hash)
  assert_eq(
    expect(step.context("agent:planner", "issue-42")).status,
    "in_progress",
  )
  let restored = expect(snapshot.restore(agent_id="agent:planner"))
  assert_eq(restored.state_hash(), snapshot.state_hash)
  let last = expect(box.snapshot_at("E4"))
  let restored_last = expect(last.restore(agent_id="agent:planner"))
  assert_eq(
    expect(restored_last.context("agent:planner", "issue-42")).status,
    "blocked",
  )
  assert_eq(box.replay_step(0).unwrap_err().code(), "E_UNKNOWN_EVENT")
}

///|
test "history lazy loading returns only the requested range" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let second = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let fourth = expect(box.set_task("issue-42", "status", "blocked"))
  let events = expect(box.load_history("E2", "E4"))
  assert_eq(events.length(), 3)
  assert_eq(events[0].clock, 2)
  assert_eq(events[1].clock, 3)
  assert_eq(events[2].clock, 4)
  let by_ids = expect(box.load_history(second.id, fourth.id))
  assert_eq(by_ids.length(), 3)
  assert_eq(box.load_history("E4", "E2").unwrap_err().code(), "E_INVALID_RANGE")
  assert_eq(box.load_history("E5", "E5").unwrap_err().code(), "E_UNKNOWN_EVENT")
}

///|
test "store history wrappers cover events replay and lazy loading" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "in_progress"))
  let _ = expect(store.put_fact("issue-42", "repo", "buildTool", "pnpm"))
  let _ = expect(
    store.add_observation("issue-42", "pnpm test", "fail", "3 failed"),
  )
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let events = expect(store.events("issue-42"))
  assert_eq(events.length(), 4)
  let replayed = expect(store.replay("issue-42", events))
  assert_eq(replayed.state_hash(), box.state_hash())
  let step = expect(store.replay_step("issue-42", 2))
  assert_eq(
    expect(step.context("agent:planner", "issue-42")).status,
    "in_progress",
  )
  assert_eq(expect(store.load_history("issue-42", "E1", "E2")).length(), 2)
  assert_eq(
    expect(store.context("issue-42", "agent:planner", as_of="E1")).status,
    "in_progress",
  )
  assert_eq(store.events("issue-404").unwrap_err().code(), "E_TASK_NOT_FOUND")
  assert_eq(
    store.replay("issue-404", []).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.replay_step("issue-404", 1).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.load_history("issue-404", "E1", "E2").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
