///|
test "reviewer view only shows observations and blockers" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "owner", "agent:reviewer"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let _ = expect(box.add_decision("how to fix", "add regression test", "lock"))
  let _ = expect(
    box.add_observation(
      "pnpm test",
      "fail",
      "3 failed",
      output_ref="artifact:a4",
    ),
  )
  let _ = expect(box.add_observation("lint", "passed", "clean"))
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let full = expect(box.context("agent:planner", "issue-42"))
  assert_eq(full.observations.length(), 2)
  assert_eq(full.facts.length(), 1)
  assert_eq(full.decisions.length(), 1)
  assert_eq(full.artifacts.length(), 1)
  assert_eq(full.policies.length(), 1)
  assert_eq(full.owner, Some("agent:reviewer"))
  let reviewer = expect(
    box.context("agent:reviewer", "issue-42", view="reviewer"),
  )
  assert_eq(reviewer.status, "blocked")
  assert_eq(reviewer.owner, None)
  assert_eq(reviewer.fields.length(), 0)
  assert_eq(reviewer.facts.length(), 0)
  assert_eq(reviewer.dependencies.length(), 0)
  assert_eq(reviewer.decisions.length(), 0)
  assert_true(reviewer.current_decision is None)
  assert_eq(reviewer.observations.length(), 2)
  assert_eq(reviewer.artifacts.length(), 0)
  assert_eq(reviewer.policies.length(), 0)
  assert_eq(reviewer.slots.length(), 0)
  assert_eq(reviewer.blocked_reasons.length(), 1)
}

///|
test "planner view keeps planning data and hides observations" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_task("issue-42", "owner", "agent:reviewer"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let _ = expect(box.add_decision("how to fix", "add regression test", "lock"))
  let _ = expect(
    box.add_observation("pnpm test", "fail", "3 failed", task_id="issue-42"),
  )
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let planner = expect(box.context("agent:planner", "issue-42", view="planner"))
  assert_eq(planner.owner, Some("agent:reviewer"))
  assert_eq(planner.fields.length(), 2)
  assert_eq(planner.facts.length(), 1)
  assert_eq(planner.decisions.length(), 1)
  assert_true(planner.current_decision is Some(_))
  assert_eq(planner.policies.length(), 1)
  assert_eq(planner.observations.length(), 0)
  assert_eq(planner.artifacts.length(), 0)
  assert_eq(planner.blocked_reasons.length(), 1)
}

///|
test "context view rejects unknown names" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.context("agent:planner", "issue-42", view="unknown").unwrap_err().code(),
    "E_INVALID_VIEW",
  )
}

///|
test "bugfix context template keeps status failed tests and current decision" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let _ = expect(box.add_decision("how to fix", "add regression test", "lock"))
  let _ = expect(box.add_observation("lint", "passed", "clean"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let bugfix = expect(
    box.context("agent:reviewer", "issue-42", template="bugfix"),
  )
  assert_eq(bugfix.status, "blocked")
  assert_eq(bugfix.owner, None)
  assert_eq(bugfix.fields.length(), 0)
  assert_eq(bugfix.facts.length(), 0)
  assert_eq(bugfix.dependencies.length(), 0)
  assert_eq(bugfix.decisions.length(), 0)
  assert_true(bugfix.current_decision is Some(_))
  assert_eq(bugfix.observations.length(), 1)
  assert_eq(bugfix.observations[0].status, "fail")
  assert_eq(bugfix.artifacts.length(), 0)
  assert_eq(bugfix.policies.length(), 0)
  assert_eq(bugfix.blocked_reasons.length(), 1)
  assert_eq(
    box
    .context("agent:planner", "issue-42", template="unknown")
    .unwrap_err()
    .code(),
    "E_UNKNOWN_TEMPLATE",
  )
}

///|
test "context budget trims low priority items" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("a", "one", "1"))
  let _ = expect(box.put_fact("b", "two", "2"))
  let _ = expect(box.put_fact("c", "three", "3"))
  let _ = expect(box.put_fact("d", "four", "4"))
  let _ = expect(box.add_observation("lint", "passed", "clean"))
  let _ = expect(box.add_observation("tsc", "passed", "clean"))
  let _ = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let _ = expect(box.add_decision("how to fix", "patch", "fast"))
  let _ = expect(box.set_policy("next", "run_all", true))
  let budget : @loomdb.ContextBudget = { max_items: Some(3), max_chars: None, }
  let context = expect(box.context("agent:planner", "issue-42", budget~))
  let items = context.slots.length() +
    context.fields.length() +
    context.facts.length() +
    context.dependencies.length() +
    context.decisions.length() +
    context.observations.length() +
    context.artifacts.length() +
    context.policies.length() +
    context.blocked_reasons.length()
  assert_true(items <= 3)
  assert_eq(context.status, "open")
  assert_true(context.current_decision is Some(_))
  assert_eq(context.policies.length(), 0)
  assert_eq(context.artifacts.length(), 0)
}

///|
test "context budget limits rendered characters" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  for index in 0..<10 {
    let _ = expect(
      box.put_fact(
        "subject-" + index.to_string(),
        "predicate",
        "long-value-" + index.to_string() + "-xxxxxxxxxxxxxxxxxxxxxxxx",
      ),
    )
  }
  let budget : @loomdb.ContextBudget = {
    max_items: None,
    max_chars: Some(400),
  }
  let context = expect(box.context("agent:planner", "issue-42", budget~))
  assert_true(context.render().length() <= 400)
  assert_true(context.facts.length() < 10)
  assert_eq(context.status, "open")
}

///|
test "context budget rejects invalid limits" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let zero_items : @loomdb.ContextBudget = {
    max_items: Some(0),
    max_chars: None,
  }
  assert_eq(
    box
    .context("agent:planner", "issue-42", budget=zero_items)
    .unwrap_err()
    .code(),
    "E_INVALID_BUDGET",
  )
  let negative_chars : @loomdb.ContextBudget = {
    max_items: None,
    max_chars: Some(-1),
  }
  assert_eq(
    box
    .context("agent:planner", "issue-42", budget=negative_chars)
    .unwrap_err()
    .code(),
    "E_INVALID_BUDGET",
  )
}

///|
test "context rendering is deterministic and sorted" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("z", "one", "1"))
  let _ = expect(box.put_fact("a", "two", "2"))
  let _ = expect(box.add_observation("lint", "passed", "clean"))
  let _ = expect(box.add_observation("tsc", "passed", "clean"))
  let first = expect(box.context("agent:planner", "issue-42"))
  let second = expect(box.context("agent:planner", "issue-42"))
  assert_eq(first.render(), second.render())
  assert_eq(first.facts[0].subject, "a")
  assert_eq(first.facts[1].subject, "z")
  assert_eq(first.observations[0].id, "o3")
  assert_eq(first.observations[1].id, "o4")
}

///|
test "merged context rendering is independent of merge direction" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.put_fact("b", "one", "1"))
  let _ = expect(a.add_observation("lint", "passed", "clean"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.put_fact("a", "two", "2"))
  let _ = expect(b.add_observation("tsc", "passed", "clean"))
  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  let forward_context = expect(forward.context("agent:observer", "issue-42"))
  let backward_context = expect(backward.context("agent:observer", "issue-42"))
  assert_eq(forward_context.render(), backward_context.render())
}

///|
test "store context wraps views and validates tasks" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_task("issue-42", "status", "blocked"))
  let context = expect(
    store.context("issue-42", "agent:reviewer", view="reviewer"),
  )
  assert_eq(context.status, "blocked")
  assert_eq(context.fields.length(), 0)
  assert_eq(context.blocked_reasons.length(), 1)
  assert_eq(
    store.context("issue-404", "agent:reviewer").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
