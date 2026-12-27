///|
test "why explains decision observation and field event" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let observation = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let decision = expect(
    box.add_decision("how to fix", "add regression test", "lock the failure", depends_on=[
      observation_id,
    ]),
  )
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let status_event = expect(box.set_task("issue-42", "status", "blocked"))
  let explanation = expect(box.why("issue-42", "status"))
  let mut decision_seen = false
  let mut observation_seen = false
  let mut field_event_seen = false
  for step in explanation.chain {
    if step.kind == "decision" && step.id == decision_id {
      decision_seen = true
    }
    if step.kind == "observation" && step.id == observation_id {
      observation_seen = true
    }
    if step.kind == "event" && step.id == status_event.id {
      field_event_seen = true
      assert_eq(step.text, "set status=blocked")
    }
  }
  assert_true(decision_seen)
  assert_true(observation_seen)
  assert_true(field_event_seen)
}

///|
test "timeline lists events in deterministic order" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let fact = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let status = expect(box.set_task("issue-42", "status", "in_progress"))
  let observation = expect(box.add_observation("pnpm test", "passed", "green"))
  let entries = box.timeline()
  assert_eq(entries.length(), 3)
  assert_eq(entries[0].position, 1)
  assert_eq(entries[0].event_id, fact.id)
  assert_eq(entries[0].kind, "fact")
  assert_true(entries[0].summary.contains("repo#buildTool=pnpm"))
  assert_eq(entries[1].position, 2)
  assert_eq(entries[1].event_id, status.id)
  assert_eq(entries[1].kind, "field")
  assert_eq(entries[1].summary, "set status=in_progress")
  assert_eq(entries[2].position, 3)
  assert_eq(entries[2].event_id, observation.id)
  assert_eq(entries[2].kind, "observation")
  assert_eq(entries[2].clock, 3)
}

///|
test "causal graph links observation decision and status" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let observation = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let decision = expect(
    box.add_decision("how to fix", "add regression test", "lock", depends_on=[
      observation_id,
    ]),
  )
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let status = expect(box.set_task("issue-42", "status", "blocked"))
  let edges = box.causal_graph()
  let mut depends_seen = false
  let mut explains_seen = false
  let mut blocks_seen = false
  let mut sets_seen = false
  for edge in edges {
    if edge.from == observation_id &&
      edge.to == decision_id &&
      edge.relation == "depends" {
      depends_seen = true
    }
    if edge.from == decision_id &&
      edge.to == "status" &&
      edge.relation == "explains" {
      explains_seen = true
    }
    if edge.from == observation_id &&
      edge.to == "status" &&
      edge.relation == "blocks" {
      blocks_seen = true
    }
    if edge.from == status.id && edge.to == "status" && edge.relation == "sets" {
      sets_seen = true
    }
  }
  assert_true(depends_seen)
  assert_true(explains_seen)
  assert_true(blocks_seen)
  assert_true(sets_seen)
}

///|
test "diff reports facts decisions and status changes" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let decision = expect(box.add_decision("how to fix", "patch", "fast"))
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(box.put_fact("repo", "ci", "true"))
  let observation = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let last = expect(box.set_task("issue-42", "status", "blocked"))
  let report = expect(box.diff(first.id, last.id))
  assert_eq(report.from, first.id)
  assert_eq(report.to, last.id)
  assert_eq(report.facts_added, ["repo#ci"])
  assert_eq(report.facts_removed.length(), 0)
  assert_eq(report.decisions_added, [decision_id])
  assert_eq(report.observations_added, [observation_id])
  assert_eq(report.status_before, "open")
  assert_eq(report.status_after, "blocked")
  assert_eq(box.diff(last.id, first.id).unwrap_err().code(), "E_INVALID_RANGE")
  assert_eq(
    box.diff(first.id, "missing-event").unwrap_err().code(),
    "E_UNKNOWN_EVENT",
  )
}

///|
test "explain rules reports policy owner blocked and open hits" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let open_rules = expect(box.explain_rules("agent:planner"))
  let mut open_seen = false
  for rule in open_rules {
    if rule.rule == "R4" {
      open_seen = true
      assert_true(rule.matched)
    }
    if rule.rule == "R3" {
      assert_false(rule.matched)
    }
  }
  assert_true(open_seen)
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let restricted = expect(box.explain_rules("agent:planner"))
  for rule in restricted {
    if rule.rule == "R1" {
      assert_true(rule.matched)
      assert_true(rule.description.contains("only_blocked"))
    }
    if rule.rule == "R4" {
      assert_false(rule.matched)
    }
  }
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let blocked_rules = expect(box.explain_rules("agent:planner"))
  let mut blocked_hit = false
  for rule in blocked_rules {
    if rule.rule == "R3" {
      blocked_hit = true
      assert_true(rule.matched)
      assert_true(rule.description.contains("blocked"))
    }
  }
  assert_true(blocked_hit)
  let _ = expect(box.set_task("issue-42", "owner", "agent:reviewer"))
  let owned_rules = expect(box.explain_rules("agent:planner"))
  for rule in owned_rules {
    if rule.rule == "R2" {
      assert_true(rule.matched)
    }
  }
}

///|
test "health reports contradictions stale decisions and unlinked observations" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.put_fact("repo", "buildTool", "pnpm", source="tool:scanner"),
  )
  let _ = expect(box.put_fact("repo", "buildTool", "npm", source="tool:manual"))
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
  let _ = expect(box.add_observation("pnpm test", "passed", "green"))
  let health = box.health()
  assert_eq(health.contradictions, 1)
  assert_eq(health.stale_decisions, 1)
  assert_eq(health.unlinked_observations, 0)
}

///|
test "audit export contains events explanations health and merge report" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_decision("how to fix", "patch", "fast"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let audit = box.export_audit()
  assert_true(audit.contains("\"taskId\":\"issue-42\""))
  assert_true(audit.contains("\"stateHash\":\"sha256:"))
  assert_true(audit.contains("\"events\":[{"))
  assert_true(audit.contains("\"explanations\":[{"))
  assert_true(audit.contains("\"health\":{\"contradictions\":"))
  assert_true(audit.contains("\"mergeReport\":{\"stateHash\":\""))
  assert_eq(audit, box.export_audit())
}

///|
// G6：安全审计日志——筛 SecuritySet/PolicySet 渲染结构化 JSON 轨迹。
test "G6 security_audit tracks security-sensitive events" {
  let b = expect(@loomdb.create_box("g6-audit", agent_id="agent:planner"))
  let _ = expect(b.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(b.set_permission("agent:executor", "write"))
  let _ = expect(b.set_field_visibility("email", "agent:stranger", false))
  let _ = expect(b.set_sensitive("email", true))
  let _ = expect(b.set_policy("retention", "30", true))
  let audit = b.security_audit()
  // 4 条安全事件（permission / field_visibility / sensitive / policy）。
  assert_true(audit.contains("\"action\":\"set_permission\""))
  assert_true(audit.contains("\"action\":\"set_field_visibility\""))
  assert_true(audit.contains("\"action\":\"set_sensitive\""))
  assert_true(audit.contains("\"action\":\"set_policy:retention\""))
  // 每条都含 who/clock/eventId/target/detail。
  assert_true(audit.contains("\"who\":\"agent:planner\""))
  assert_true(audit.contains("\"eventId\":\""))
  assert_true(audit.contains("\"target\":\"email\""))
  // 非安全事件（put_fact）不进审计轨迹。
  assert_true(!audit.contains("put_fact"))
}

///|
// G6：security_audit 是纯派生视图，不改变 stateHash。
test "G6 security_audit is read-only" {
  let b = expect(@loomdb.create_box("g6-ro", agent_id="agent:planner"))
  let _ = expect(b.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(b.set_sensitive("email", true))
  let before = b.state_hash()
  let _ = b.security_audit()
  assert_eq(b.state_hash(), before)
}

///|
test "store debug wrappers cover all queries and missing tasks" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  assert_eq(expect(store.timeline("issue-42")).length(), 1)
  assert_eq(expect(store.causal_graph("issue-42")).length(), 0)
  let report = expect(store.diff("issue-42", event.id, event.id))
  assert_eq(report.facts_added.length(), 0)
  assert_eq(
    expect(store.explain_rules("issue-42", "agent:planner")).length(),
    4,
  )
  let health = expect(store.health("issue-42"))
  assert_eq(health.contradictions, 0)
  assert_true(
    expect(store.export_audit("issue-42")).contains("\"taskId\":\"issue-42\""),
  )
  assert_eq(store.timeline("issue-404").unwrap_err().code(), "E_TASK_NOT_FOUND")
  assert_eq(
    store.causal_graph("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.diff("issue-404", event.id, event.id).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.explain_rules("issue-404", "agent:planner").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(store.health("issue-404").unwrap_err().code(), "E_TASK_NOT_FOUND")
  assert_eq(
    store.export_audit("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
