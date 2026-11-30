///|
test "observation defaults to the current task and keeps output refs" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    box.add_observation(
      "pnpm test",
      "passed",
      "all green",
      output_ref="artifact:a9",
    ),
  )
  let id = match event.kind {
    ObservationAdded(id, tool, status, summary, task_id, output_ref) => {
      assert_eq(id, "o1")
      assert_eq(tool, "pnpm test")
      assert_eq(status, "passed")
      assert_eq(summary, "all green")
      assert_eq(task_id, "issue-42")
      assert_eq(output_ref, Some("artifact:a9"))
      id
    }
    _ => abort("expected observation event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.observations.length(), 1)
  assert_eq(context.observations[0].id, id)
  assert_eq(context.observations[0].output_ref, Some("artifact:a9"))
  assert_eq(context.status, "open")
}

///|
test "observation task reference is optional but must match" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.add_observation("pnpm test", "passed", "all green", task_id="issue-42"),
  )
  assert_eq(
    box
    .add_observation("pnpm test", "passed", "all green", task_id="issue-404")
    .unwrap_err()
    .code(),
    "E_TASK_MISMATCH",
  )
  assert_eq(box.event_count(), 1)
}

///|
test "batch observations write every entry in order" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let inputs : Array[@loomdb.ObservationInput] = [
    {
      tool: "pnpm test",
      status: "fail",
      summary: "3 failed",
      task_ref: None,
      output_ref: Some("artifact:a9"),
    },
    {
      tool: "tsc",
      status: "passed",
      summary: "clean",
      task_ref: Some("issue-42"),
      output_ref: None,
    },
  ]
  let events = expect(box.add_observations(inputs))
  assert_eq(events.length(), 2)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.observations.length(), 2)
  assert_eq(context.observations[0].id, "o1")
  assert_eq(context.observations[0].status, "fail")
  assert_eq(context.observations[0].output_ref, Some("artifact:a9"))
  assert_eq(context.observations[1].id, "o2")
  assert_eq(context.observations[1].tool, "tsc")
  assert_eq(context.observations[1].output_ref, None)
  assert_eq(context.status, "blocked")
}

///|
test "batch observations reject the whole batch on invalid input" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let bad_summary : Array[@loomdb.ObservationInput] = [
    {
      tool: "pnpm test",
      status: "passed",
      summary: "ok",
      task_ref: None,
      output_ref: None,
    },
    {
      tool: "tsc",
      status: "passed",
      summary: " ",
      task_ref: None,
      output_ref: None,
    },
  ]
  assert_eq(
    box.add_observations(bad_summary).unwrap_err().code(),
    "E_EMPTY_SUMMARY",
  )
  assert_eq(box.event_count(), 0)
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).observations.length(),
    0,
  )
  let bad_task : Array[@loomdb.ObservationInput] = [
    {
      tool: "pnpm test",
      status: "passed",
      summary: "ok",
      task_ref: Some("issue-404"),
      output_ref: None,
    },
  ]
  assert_eq(
    box.add_observations(bad_task).unwrap_err().code(),
    "E_TASK_MISMATCH",
  )
  assert_eq(box.event_count(), 0)
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).observations.length(),
    0,
  )
}

///|
test "failed observations block the task and drive next actions" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.add_observation(
      "pnpm test",
      "fail",
      "3 failed",
      output_ref="artifact:log-7",
    ),
  )
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.status, "blocked")
  let blockers = expect(box.blockers("issue-42"))
  assert_eq(blockers.length(), 1)
  assert_eq(blockers[0].observation_id, "o1")
  assert_eq(blockers[0].output_ref, Some("artifact:log-7"))
  let actions = expect(box.next("agent:planner", "issue-42"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].description, "write regression test for issue-42")
  assert_true(actions[0].reason.contains("latest failure: 3 failed"))
}

///|
test "why includes observation output refs" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let observation = expect(
    box.add_observation(
      "pnpm test",
      "fail",
      "3 failed",
      output_ref="artifact:log-7",
    ),
  )
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let explanation = expect(box.why("issue-42", "status"))
  let mut found = false
  for step in explanation.chain {
    if step.kind == "observation" && step.id == observation_id {
      found = true
      assert_eq(step.text, "3 failed (output: artifact:log-7)")
    }
  }
  assert_true(found)
}

///|
test "observation output refs survive export compaction and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.add_observation(
      "pnpm test",
      "passed",
      "all green",
      output_ref="artifact:a9",
    ),
  )
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).observations[0].output_ref,
    Some("artifact:a9"),
  )
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(
    expect(jsonl.context("agent:copy", "issue-42")).observations[0].output_ref,
    Some("artifact:a9"),
  )
  let _ = expect(box.compact())
  assert_eq(
    expect(box.context("agent:copy", "issue-42")).observations[0].output_ref,
    Some("artifact:a9"),
  )
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(packed.context("agent:copy", "issue-42")).observations[0].output_ref,
    Some("artifact:a9"),
  )
}

///|
test "store observation writes cover single and batch modes" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    store.add_observation(
      "issue-42",
      "pnpm test",
      "passed",
      "green",
      output_ref="artifact:a1",
    ),
  )
  let inputs : Array[@loomdb.ObservationInput] = [
    {
      tool: "tsc",
      status: "passed",
      summary: "clean",
      task_ref: None,
      output_ref: None,
    },
  ]
  let events = expect(store.add_observations("issue-42", inputs))
  assert_eq(events.length(), 1)
  let context = expect(
    store.box("issue-42").unwrap().context("agent:planner", "issue-42"),
  )
  assert_eq(context.observations.length(), 2)
  assert_eq(context.observations[0].output_ref, Some("artifact:a1"))
  assert_eq(
    store
    .add_observation("issue-404", "tool", "passed", "ok")
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.add_observations("issue-404", inputs).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
