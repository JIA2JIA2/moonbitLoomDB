///|
test "contradictions returns conflicting event ids" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let pnpm = expect(planner.put_fact("repo:loombot", "buildTool", "pnpm"))
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let npm = expect(reviewer.put_fact("repo:loombot", "buildTool", "npm"))
  let merged = expect(@loomdb.merge_to_box(planner, reviewer))
  let conflicts = merged.contradictions()
  assert_eq(conflicts.length(), 1)
  let conflict = conflicts[0]
  assert_eq(conflict.subject, "repo:loombot")
  assert_eq(conflict.predicate, "buildTool")
  assert_eq(conflict.event_ids.length(), 2)
  assert_eq(conflict.values.length(), 2)
  assert_eq(conflict.values[0], "npm")
  assert_eq(conflict.values[1], "pnpm")
  assert_eq(conflict.event_ids[0], npm.id)
  assert_eq(conflict.event_ids[1], pnpm.id)
  assert_eq(conflict.authors[0], "agent:reviewer")
  assert_eq(conflict.authors[1], "agent:planner")
  assert_eq(conflict.sources[0], Some("agent:reviewer"))
  assert_eq(conflict.sources[1], Some("agent:planner"))
}

///|
test "contradictions are independent of merge order" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let pnpm = expect(planner.put_fact("repo:loombot", "buildTool", "pnpm"))
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let npm = expect(reviewer.put_fact("repo:loombot", "buildTool", "npm"))
  let forward = expect(@loomdb.merge_to_box(planner, reviewer))
  let backward = expect(@loomdb.merge_to_box(reviewer, planner))
  for merged in [forward, backward] {
    let conflicts = merged.contradictions()
    assert_eq(conflicts.length(), 1)
    assert_eq(conflicts[0].values, ["npm", "pnpm"])
    assert_eq(conflicts[0].event_ids, [npm.id, pnpm.id])
  }
}

///|
test "contradictions ignore unrelated and identical writes" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo:loombot", "testCommand", "pnpm test"))
  assert_eq(box.contradictions().length(), 0)
  let other = expect(@loomdb.create_box("issue-42", agent_id="agent:other"))
  let _ = expect(other.put_fact("repo:loombot", "buildTool", "pnpm"))
  let merged = expect(@loomdb.merge_to_box(box, other))
  assert_eq(merged.contradictions().length(), 0)
}

///|
test "contradictions ignore sequential rewrites by one owner" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "yarn"))
  assert_eq(box.contradictions().length(), 0)
}

///|
test "contradictions detect different sources written by one agent" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:writer"))
  let a = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", source="tool:scanner"),
  )
  let b = expect(
    box.put_fact("repo:loombot", "buildTool", "npm", source="tool:manual"),
  )
  let conflicts = box.contradictions()
  assert_eq(conflicts.length(), 1)
  assert_eq(conflicts[0].sources, [Some("tool:manual"), Some("tool:scanner")])
  assert_eq(conflicts[0].event_ids, [b.id, a.id])
}

///|
test "contradictions report every conflicting value" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let pnpm = expect(a.put_fact("repo:loombot", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let npm = expect(b.put_fact("repo:loombot", "buildTool", "npm"))
  let c = expect(@loomdb.create_box("issue-42", agent_id="agent:c"))
  let yarn = expect(c.put_fact("repo:loombot", "buildTool", "yarn"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let merged = expect(@loomdb.merge_to_box(ab, c))
  let conflicts = merged.contradictions()
  assert_eq(conflicts.length(), 1)
  assert_eq(conflicts[0].values.length(), 3)
  assert_eq(conflicts[0].values, ["npm", "pnpm", "yarn"])
  assert_eq(conflicts[0].event_ids.length(), 3)
  assert_eq(conflicts[0].event_ids[0], npm.id)
  assert_eq(conflicts[0].event_ids[1], pnpm.id)
  assert_eq(conflicts[0].event_ids[2], yarn.id)
}

///|
test "retraction resolves a contradiction" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(planner.put_fact("repo:loombot", "buildTool", "pnpm"))
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let _ = expect(reviewer.put_fact("repo:loombot", "buildTool", "npm"))
  let merged = expect(@loomdb.merge_to_box(planner, reviewer))
  assert_eq(merged.contradictions().length(), 1)
  let _ = expect(merged.retract_fact("repo:loombot", "buildTool"))
  assert_eq(merged.contradictions().length(), 0)
}

///|
test "contradictions survive export import and jsonl import" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let pnpm = expect(planner.put_fact("repo:loombot", "buildTool", "pnpm"))
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let npm = expect(reviewer.put_fact("repo:loombot", "buildTool", "npm"))
  let merged = expect(@loomdb.merge_to_box(planner, reviewer))
  let restored = expect(@loomdb.import_box(merged.export_text(), "agent:copy"))
  let text_conflicts = restored.contradictions()
  assert_eq(text_conflicts.length(), 1)
  assert_eq(text_conflicts[0].event_ids, [npm.id, pnpm.id])
  let imported = expect(
    @loomdb.import_events_jsonl(
      merged.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  let jsonl_conflicts = imported.contradictions()
  assert_eq(jsonl_conflicts.length(), 1)
  assert_eq(jsonl_conflicts[0].event_ids, [npm.id, pnpm.id])
}

///|
test "store exposes contradictions for a task" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:writer"))
  let _ = expect(
    store.put_fact(
      "issue-42",
      "repo:loombot",
      "buildTool",
      "pnpm",
      source="tool:scanner",
    ),
  )
  let _ = expect(
    store.put_fact(
      "issue-42",
      "repo:loombot",
      "buildTool",
      "npm",
      source="tool:manual",
    ),
  )
  let conflicts = expect(store.contradictions("issue-42"))
  assert_eq(conflicts.length(), 1)
  assert_eq(conflicts[0].values, ["npm", "pnpm"])
  assert_eq(box.contradictions().length(), 1)
  let missing = store.contradictions("issue-404").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}
