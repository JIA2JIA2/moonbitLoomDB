///|
test "blockers returns the blocking observation" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  for i in 0..<22 {
    let _ = expect(box.put_fact("repo", "f" + i.to_string(), "v"))
  }
  let observation = expect(
    box.add_observation(
      "pnpm test",
      "failed",
      "pnpm test 失败，3 failed",
      task_id="issue-42",
    ),
  )
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  assert_eq(observation_id, "o23")
  let blockers = expect(store.blockers("issue-42"))
  assert_eq(blockers.length(), 1)
  assert_eq(blockers[0].observation_id, "o23")
  assert_eq(blockers[0].tool, "pnpm test")
  assert_eq(blockers[0].status, "failed")
  assert_eq(blockers[0].summary, "pnpm test 失败，3 failed")
  assert_eq(blockers[0].reason, "observation:o23 failed")
}

///|
test "failed observations block an unset task status until reopened" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.add_observation("pnpm test", "failed", "3 failed", task_id="issue-42"),
  )
  assert_eq(expect(box.context("agent:planner", "issue-42")).status, "blocked")
  assert_eq(expect(box.blockers("issue-42")).length(), 1)
  let _ = expect(box.set_task("issue-42", "status", "open"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).status, "open")
  assert_eq(expect(box.blockers("issue-42")).length(), 0)
}

///|
test "blockers reports every failing observation" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    box.add_observation("pnpm test", "failed", "3 failed", task_id="issue-42"),
  )
  let _ = expect(
    box.add_observation("tsc", "error", "type error", task_id="issue-42"),
  )
  let _ = expect(
    box.add_observation("lint", "passed", "clean", task_id="issue-42"),
  )
  let _ = expect(
    box.add_observation(
      "deploy",
      "blocked",
      "permission denied",
      task_id="issue-42",
    ),
  )
  let blockers = expect(box.blockers("issue-42"))
  assert_eq(blockers.length(), 3)
  assert_eq(blockers[0].reason, "observation:o2 failed")
  assert_eq(blockers[1].reason, "observation:o3 error")
  assert_eq(blockers[2].reason, "observation:o5 blocked")
  assert_eq(blockers[1].tool, "tsc")
}

///|
test "blockers is empty for a blocked task without failing observations" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    box.add_observation("lint", "passed", "clean", task_id="issue-42"),
  )
  assert_eq(expect(box.blockers("issue-42")).length(), 0)
}

///|
test "blockers merge across agents" {
  let state_box = expect(
    @loomdb.create_box("issue-42", agent_id="agent:planner"),
  )
  let _ = expect(state_box.set_task("issue-42", "status", "blocked"))
  let observation_box = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let _ = expect(
    observation_box.add_observation(
      "pnpm test",
      "failed",
      "3 failed",
      task_id="issue-42",
    ),
  )
  let forward = expect(@loomdb.merge_to_box(state_box, observation_box))
  let backward = expect(@loomdb.merge_to_box(observation_box, state_box))
  for merged in [forward, backward] {
    let blockers = expect(merged.blockers("issue-42"))
    assert_eq(blockers.length(), 1)
    assert_eq(blockers[0].reason, "observation:o1 failed")
    assert_eq(blockers[0].summary, "3 failed")
  }
}

///|
test "blockers survive compaction snapshot and export" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    box.add_observation("pnpm test", "failed", "3 failed", task_id="issue-42"),
  )
  let before_hash = box.state_hash()
  let snapshot = expect(store.snapshot("issue-42"))
  let restored = expect(snapshot.restore(agent_id="agent:copy"))
  assert_eq(
    expect(restored.blockers("issue-42"))[0].reason,
    "observation:o2 failed",
  )
  let report = expect(store.compact("issue-42"))
  assert_eq(report.removed, 2)
  assert_eq(box.state_hash(), before_hash)
  assert_eq(expect(box.blockers("issue-42"))[0].reason, "observation:o2 failed")
  let imported = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(
    expect(imported.blockers("issue-42"))[0].reason,
    "observation:o2 failed",
  )
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(unpacked.blockers("issue-42"))[0].reason,
    "observation:o2 failed",
  )
}

///|
test "blockers validates task ids" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let missing = store.blockers("issue-404").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let mismatch = box.blockers("issue-43").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
}
