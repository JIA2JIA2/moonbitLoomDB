///|
fn action_id_from_event(event : @loomdb.Event) -> String {
  match event.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => abort("expected action event")
  }
}

///|
fn passed_observation(
  tool : String,
  summary : String,
) -> @loomdb.ObservationInput {
  { tool, status: "passed", summary, task_ref: None, output_ref: None, }
}

///|
fn failed_observation(
  tool : String,
  summary : String,
) -> @loomdb.ObservationInput {
  { tool, status: "fail", summary, task_ref: None, output_ref: None, }
}

///|
test "next returns derived action and deduplicates failures" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.add_observation("tsc", "fail", "type error"))
  let actions = expect(box.next("agent:reviewer", "issue-42"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].id, "a1")
  assert_eq(actions[0].key, "write-regression-test")
  assert_eq(actions[0].priority, "P0")
  assert_eq(actions[0].description, "write regression test for issue-42")
}

///|
test "action policy adds suggest fix on failure" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let before = expect(box.next("agent:planner", "issue-42"))
  assert_eq(before.length(), 1)
  let _ = expect(box.set_policy("action", "suggest_fix_on_failure", true))
  let actions = expect(box.next("agent:planner", "issue-42"))
  assert_eq(actions.length(), 2)
  let mut suggest_seen = false
  let mut regression_seen = false
  for action in actions {
    if action.key == "suggest-fix" {
      suggest_seen = true
      assert_eq(action.priority, "P0")
    }
    if action.key == "write-regression-test" {
      regression_seen = true
    }
  }
  assert_true(suggest_seen)
  assert_true(regression_seen)
}

///|
test "actions sort by priority and deduplicate keys" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_action("p1", "lower priority", "P1"))
  let first_id = action_id_from_event(first)
  let _ = expect(box.add_action("p0", "higher priority", "P0"))
  let actions = expect(box.next("agent:planner", "issue-42"))
  assert_eq(actions.length(), 2)
  assert_eq(actions[0].priority, "P0")
  assert_eq(actions[1].id, first_id)
  let duplicate = expect(box.add_action("p1", "replacement", "P0"))
  let duplicate_id = action_id_from_event(duplicate)
  let deduped = expect(box.next("agent:planner", "issue-42"))
  assert_eq(deduped.length(), 2)
  let mut p1_count = 0
  for action in deduped {
    if action.key == "p1" {
      p1_count = p1_count + 1
      assert_eq(action.id, duplicate_id)
      assert_eq(action.description, "replacement")
    }
  }
  assert_eq(p1_count, 1)
}

///|
test "complete action writes observation and hides action" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 1)
  let events = expect(
    box.complete_action("a1", passed_observation("pnpm test", "fixed")),
  )
  assert_eq(events.length(), 2)
  let actions = box.actions()
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].id, "a1")
  assert_eq(actions[0].status, "done")
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 0)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.observations.length(), 2)
}

///|
test "approval gates actions until approved" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    box.add_action("review", "review patch", "P1", requires_approval=true),
  )
  let id = action_id_from_event(event)
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 0)
  let actions = box.actions()
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].status, "pending_approval")
  let _ = expect(box.approve_action(id))
  let next = expect(box.next("agent:planner", "issue-42"))
  assert_eq(next.length(), 1)
  assert_eq(next[0].status, "approved")
  assert_eq(box.actions()[0].status, "approved")
}

///|
test "action dependencies block until predecessors finish" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_action("first", "first step", "P0"))
  let first_id = action_id_from_event(first)
  let second = expect(
    box.add_action("second", "second step", "P0", depends_on=[first_id]),
  )
  let second_id = action_id_from_event(second)
  let actions = box.actions()
  assert_eq(actions.length(), 2)
  let mut blocked_seen = false
  for action in actions {
    if action.id == second_id {
      blocked_seen = true
      assert_eq(action.status, "blocked")
      assert_true(action.reason.contains(first_id))
    }
  }
  assert_true(blocked_seen)
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 2)
  let _ = expect(
    box.complete_action(first_id, passed_observation("tool", "step one done")),
  )
  let after = box.actions()
  let mut second_pending = false
  for action in after {
    if action.id == second_id {
      second_pending = true
      assert_eq(action.status, "pending")
    }
  }
  assert_true(second_pending)
  let next = expect(box.next("agent:planner", "issue-42"))
  assert_eq(next.length(), 1)
  assert_eq(next[0].id, second_id)
}

///|
test "failed actions expose retry plans" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    box.add_action(
      "flaky",
      "run flaky test",
      "P0",
      retry_delay_minutes=10,
      retry_max_attempts=3,
    ),
  )
  let id = action_id_from_event(event)
  let initial = box.actions()
  assert_eq(initial.length(), 1)
  assert_eq(initial[0].retry_plan.length(), 3)
  assert_eq(initial[0].retry_plan[0], "retry 1 after 10m")
  let _ = expect(
    box.complete_action(id, failed_observation("pnpm test", "still failing")),
  )
  let failed = box.actions()
  assert_eq(failed.length(), 1)
  assert_eq(failed[0].status, "failed")
  assert_eq(failed[0].retry_plan.length(), 2)
  assert_eq(failed[0].retry_plan[0], "retry 2 after 10m")
}

///|
test "plan builds dependent action tree" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let plan = expect(box.plan("fix issue-42"))
  assert_eq(plan.goal, "fix issue-42")
  assert_eq(plan.nodes.length(), 3)
  assert_eq(plan.nodes[0].status, "pending")
  assert_eq(plan.nodes[1].status, "blocked")
  assert_eq(plan.nodes[1].depends_on, [plan.nodes[0].action_id])
  assert_eq(plan.nodes[2].status, "blocked")
  assert_eq(plan.nodes[2].depends_on, [plan.nodes[1].action_id])
  let actions = box.actions()
  assert_eq(actions.length(), 3)
  let _ = expect(
    box.complete_action(
      plan.nodes[0].action_id,
      passed_observation("tool", "test written"),
    ),
  )
  let after = box.actions()
  let mut second_pending = false
  for action in after {
    if action.id == plan.nodes[1].action_id {
      second_pending = true
      assert_eq(action.status, "pending")
    }
  }
  assert_true(second_pending)
}

///|
test "actions survive export compaction jsonl and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    box.add_action(
      "review",
      "review patch",
      "P1",
      requires_approval=true,
      retry_delay_minutes=5,
      retry_max_attempts=2,
    ),
  )
  let id = action_id_from_event(event)
  let _ = expect(box.approve_action(id))
  let _ = expect(
    box.complete_action(id, passed_observation("review", "looks good")),
  )
  assert_eq(box.actions()[0].status, "done")
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(restored.actions().length(), 1)
  assert_eq(restored.actions()[0].status, "done")
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(jsonl.actions()[0].status, "done")
  let _ = expect(box.compact())
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(compacted.state_hash(), before_hash)
  assert_eq(compacted.actions()[0].status, "done")
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.actions().length(), 1)
  assert_eq(packed.actions()[0].status, "done")
}

///|
test "store action wrappers cover create approve complete and plan" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    store.add_action("issue-42", "review", "review patch", "P1"),
  )
  let id = action_id_from_event(event)
  assert_eq(expect(store.actions("issue-42")).length(), 1)
  let _ = expect(store.approve_action("issue-42", id))
  let _ = expect(
    store.complete_action(
      "issue-42",
      id,
      passed_observation("review", "approved"),
    ),
  )
  assert_eq(expect(store.actions("issue-42"))[0].status, "done")
  let plan = expect(store.plan("issue-42", "ship it"))
  assert_eq(plan.nodes.length(), 3)
  assert_eq(expect(store.next("issue-42", "agent:planner")).length(), 3)
  assert_eq(
    store.add_action("issue-404", "k", "d", "P0").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.approve_action("issue-404", "a1").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store
    .complete_action("issue-404", "a1", passed_observation("tool", "ok"))
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(store.actions("issue-404").unwrap_err().code(), "E_TASK_NOT_FOUND")
  assert_eq(
    store.plan("issue-404", "goal").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
test "action validation rejects invalid definitions" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.add_action("", "description", "P0").unwrap_err().code(),
    "E_EMPTY_ACTION_KEY",
  )
  assert_eq(
    box.add_action("key", "", "P0").unwrap_err().code(),
    "E_EMPTY_ACTION_DESCRIPTION",
  )
  assert_eq(
    box.add_action("key", "description", "").unwrap_err().code(),
    "E_EMPTY_ACTION_PRIORITY",
  )
  assert_eq(
    box
    .add_action(
      "key",
      "description",
      "P0",
      retry_delay_minutes=0,
      retry_max_attempts=3,
    )
    .unwrap_err()
    .code(),
    "E_INVALID_RETRY_POLICY",
  )
  assert_eq(
    box.approve_action("missing").unwrap_err().code(),
    "E_ACTION_NOT_FOUND",
  )
  assert_eq(
    box
    .complete_action("missing", passed_observation("tool", "ok"))
    .unwrap_err()
    .code(),
    "E_ACTION_NOT_FOUND",
  )
  assert_eq(box.plan(" ").unwrap_err().code(), "E_EMPTY_GOAL")
}
