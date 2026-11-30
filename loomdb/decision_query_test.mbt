///|
test "list decisions returns all decisions in event order" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("q1", "choice-1", "reason-1"))
  let second = expect(box.add_decision("q2", "choice-2", "reason-2"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let decisions = box.list_decisions()
  assert_eq(decisions.length(), 2)
  assert_eq(decisions[0].id, first_id)
  assert_eq(decisions[0].question, "q1")
  assert_eq(decisions[0].choice, "choice-1")
  assert_eq(decisions[1].id, second_id)
  assert_eq(decisions[1].question, "q2")
  assert_eq(decisions[1].choice, "choice-2")
}

///|
test "why decision resolves dependencies and supersession chain" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let observation = expect(
    box.add_observation("pnpm test", "failed", "3 failed", task_id="issue-42"),
  )
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let first = expect(box.add_decision("how to fix", "patch", "fast but risky"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock the failure first",
      supersedes=first_id,
      depends_on=[
        "fact:repo#buildTool",
        "observation:" + observation_id,
        "missing:thing",
      ],
    ),
  )
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let explanation = expect(box.why_decision(second_id))
  assert_eq(explanation.id, second_id)
  assert_eq(explanation.question, "how to fix")
  assert_eq(explanation.choice, "add regression test")
  assert_eq(explanation.rationale, "lock the failure first")
  assert_eq(explanation.supersedes, Some(first_id))
  assert_eq(explanation.superseded_by, None)
  assert_eq(explanation.depends_on.length(), 3)
  let mut own_seen = false
  let mut supersede_seen = false
  let mut fact_seen = false
  let mut observation_seen = false
  let mut missing_seen = false
  for step in explanation.chain {
    if step.kind == "decision" && step.id == second_id {
      own_seen = true
      assert_true(step.text.contains("lock the failure first"))
      assert_eq(step.rationale, Some("lock the failure first"))
    }
    if step.kind == "supersedes" && step.id == first_id {
      supersede_seen = true
      assert_true(step.text.contains("how to fix -> patch"))
    }
    if step.kind == "fact" && step.id == "fact:repo#buildTool" {
      fact_seen = true
      assert_eq(step.text, "repo=pnpm")
    }
    if step.kind == "observation" && step.id == observation_id {
      observation_seen = true
      assert_eq(step.text, "3 failed")
    }
    if step.kind == "missing" && step.id == "missing:thing" {
      missing_seen = true
      assert_true(step.text.contains("unresolved reference"))
    }
  }
  assert_true(own_seen)
  assert_true(supersede_seen)
  assert_true(fact_seen)
  assert_true(observation_seen)
  assert_true(missing_seen)
  let previous = expect(box.why_decision(first_id))
  let mut superseded_seen = false
  for step in previous.chain {
    if step.kind == "superseded_by" && step.id == second_id {
      superseded_seen = true
      assert_eq(step.rationale, Some("lock the failure first"))
    }
  }
  assert_true(superseded_seen)
}

///|
test "decision history groups decisions by question" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("which fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(box.add_decision("which tool", "pnpm", "locked"))
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let third = expect(
    box.add_decision(
      "which fix",
      "add regression test",
      "lock first",
      supersedes=first_id,
    ),
  )
  let third_id = match third.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let fix_history = expect(box.decision_history("which fix"))
  assert_eq(fix_history.length(), 2)
  assert_eq(fix_history[0].id, first_id)
  assert_eq(fix_history[1].id, third_id)
  assert_eq(fix_history[1].supersedes, Some(first_id))
  let tool_history = expect(box.decision_history("which tool"))
  assert_eq(tool_history.length(), 1)
  assert_eq(tool_history[0].id, second_id)
  assert_eq(box.decision_history(" ").unwrap_err().code(), "E_EMPTY_QUESTION")
  assert_eq(
    box.decision_history("unknown question").unwrap_err().code(),
    "E_DECISION_NOT_FOUND",
  )
}

///|
test "decision dependencies reject cycles" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("q1", "c1", "r1"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(box.add_decision("q2", "c2", "r2"))
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(box.link_decision(first_id, second_id))
  assert_eq(
    box.link_decision(second_id, first_id).unwrap_err().code(),
    "E_DECISION_CYCLE",
  )
  assert_eq(
    box.link_decision(first_id, first_id).unwrap_err().code(),
    "E_DECISION_CYCLE",
  )
  let _ = expect(box.link_decision(first_id, "observation:o99"))
  let decisions = box.list_decisions()
  assert_eq(decisions[0].depends_on, [second_id, "observation:o99"])
  assert_eq(decisions[1].depends_on.length(), 0)
}

///|
test "why decision reports unknown and blank ids" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.why_decision("decision:d99").unwrap_err().code(),
    "E_DECISION_NOT_FOUND",
  )
  assert_eq(box.why_decision("").unwrap_err().code(), "E_DECISION_NOT_FOUND")
}

///|
test "decision queries survive export compaction and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let first = expect(box.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock the failure first",
      supersedes=first_id,
      depends_on=["fact:repo#buildTool"],
    ),
  )
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.list_decisions().length(), 2)
  let restored_explanation = expect(restored.why_decision(second_id))
  assert_eq(restored_explanation.supersedes, Some(first_id))
  assert_eq(expect(restored.decision_history("how to fix")).length(), 2)
  let _ = expect(box.compact())
  assert_eq(box.list_decisions().length(), 2)
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.list_decisions().length(), 2)
  assert_eq(
    expect(packed.why_decision(second_id)).choice,
    "add regression test",
  )
}

///|
test "store decision queries cover listing and history" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(store.add_decision("issue-42", "q1", "c1", "r1"))
  let id = match event.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let decisions = expect(store.list_decisions("issue-42"))
  assert_eq(decisions.length(), 1)
  assert_eq(decisions[0].id, id)
  assert_eq(expect(store.why_decision("issue-42", id)).choice, "c1")
  assert_eq(expect(store.decision_history("issue-42", "q1")).length(), 1)
  assert_eq(box.list_decisions().length(), 1)
  assert_eq(
    store.list_decisions("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.why_decision("issue-404", id).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.decision_history("issue-404", "q1").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
test "stale decisions report replaced decisions still referenced" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let replacement = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock the failure first",
      supersedes=first_id,
    ),
  )
  let replacement_id = match replacement.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let consumer = expect(
    box.add_decision("what next", "run tests", "verify", depends_on=[first_id]),
  )
  let consumer_id = match consumer.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let stale = box.stale_decisions()
  assert_eq(stale.length(), 1)
  assert_eq(stale[0].id, first_id)
  assert_eq(stale[0].superseded_by, replacement_id)
  assert_eq(stale[0].referenced_by, [consumer_id])
}

///|
test "stale decisions ignore unreferenced and current decisions" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let replacement = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock",
      supersedes=first_id,
    ),
  )
  let replacement_id = match replacement.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(
    box.add_decision("what next", "run tests", "verify", depends_on=[
      replacement_id,
    ]),
  )
  assert_eq(box.stale_decisions().length(), 0)
}

///|
test "stale decisions list every referencing decision in order" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock",
      supersedes=first_id,
    ),
  )
  let third = expect(
    box.add_decision("follow-up", "rerun", "verify", depends_on=[first_id]),
  )
  let third_id = match third.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let fourth = expect(
    box.add_decision("cleanup", "remove", "tidy", depends_on=[first_id]),
  )
  let fourth_id = match fourth.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let stale = box.stale_decisions()
  assert_eq(stale.length(), 1)
  assert_eq(stale[0].id, first_id)
  assert_eq(stale[0].referenced_by, [third_id, fourth_id])
}

///|
test "store stale decisions cover missing boxes" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("how to fix", "patch", "fast"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock",
      supersedes=first_id,
    ),
  )
  let _ = expect(
    box.add_decision("follow-up", "rerun", "verify", depends_on=[first_id]),
  )
  assert_eq(expect(store.stale_decisions("issue-42")).length(), 1)
  assert_eq(
    store.stale_decisions("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
