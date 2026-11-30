///|
test "fact validTo expires from default context but remains queryable" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    store.put_fact(
      "issue-42",
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_to="2026-12-01",
    ),
  )
  let _ = expect(store.set_now("issue-42", "2026-11-30"))
  let current = expect(box.context("agent:planner", "issue-42"))
  assert_eq(current.as_of, "2026-11-30")
  assert_eq(current.facts.length(), 1)
  assert_eq(current.facts[0].valid_to, Some("2026-12-01"))
  assert_eq(current.facts[0].valid_from, None)
  let _ = expect(store.set_now("issue-42", "2026-12-02"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 0)
  let edge = expect(
    box.context("agent:planner", "issue-42", as_of="2026-12-01"),
  )
  assert_eq(edge.facts.length(), 1)
  let expired = expect(
    box.context("agent:planner", "issue-42", as_of="2026-12-02"),
  )
  assert_eq(expired.facts.length(), 0)
}

///|
test "fact validity range gates default context" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    store.put_fact(
      "issue-42",
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_from="2026-12-01",
    ),
  )
  let _ = expect(
    store.put_fact(
      "issue-42",
      "repo:loombot",
      "testCommand",
      "pnpm test",
      valid_from="2026-11-01",
      valid_to="2026-11-30",
    ),
  )
  let always = expect(
    store.put_fact("issue-42", "repo:loombot", "license", "MIT"),
  )
  let _ = expect(store.set_now("issue-42", "2026-11-15"))
  let mid = expect(box.context("agent:planner", "issue-42"))
  assert_eq(mid.facts.length(), 2)
  assert_eq(mid.facts[0].predicate, "license")
  assert_eq(mid.facts[1].predicate, "testCommand")
  let future = expect(
    box.context("agent:planner", "issue-42", as_of="2026-12-02"),
  )
  assert_eq(future.facts.length(), 2)
  assert_eq(future.facts[0].predicate, "license")
  assert_eq(future.facts[1].predicate, "buildTool")
  let before = expect(
    box.context("agent:planner", "issue-42", as_of="2026-10-31"),
  )
  assert_eq(before.facts.length(), 1)
  assert_eq(before.facts[0].predicate, "license")
  assert_eq(always.author, "agent:planner")
}

///|
test "fact rewrite replaces validity range" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", valid_to="2026-12-01"),
  )
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "npm"))
  let _ = expect(box.set_now("2030-01-01"))
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "npm")
  assert_eq(context.facts[0].valid_to, None)
  let _ = expect(
    box.put_fact(
      "repo:loombot",
      "buildTool",
      "yarn",
      valid_from="2027-01-01",
      valid_to="2027-12-31",
    ),
  )
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 0)
  let inside = expect(
    box.context("agent:planner", "issue-42", as_of="2027-06-01"),
  )
  assert_eq(inside.facts.length(), 1)
  assert_eq(inside.facts[0].object, "yarn")
}

///|
test "fact validity survives merge and conflict resolution" {
  let low = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(
    low.put_fact("repo:loombot", "buildTool", "pnpm", valid_to="2026-12-01"),
  )
  let high = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(high.put_fact("repo", "noise", "value"))
  let _ = expect(
    high.put_fact("repo:loombot", "buildTool", "npm", valid_to="2028-12-01"),
  )
  let ab = expect(@loomdb.merge_to_box(low, high))
  let ba = expect(@loomdb.merge_to_box(high, low))
  for merged in [ab, ba] {
    let _ = expect(merged.set_now("2027-06-01"))
    let context = expect(merged.context("agent:observer", "issue-42"))
    let mut value = ""
    let mut valid_to : String? = None
    for fact in context.facts {
      if fact.subject == "repo:loombot" && fact.predicate == "buildTool" {
        value = fact.object
        valid_to = fact.valid_to
      }
    }
    assert_eq(value, "npm")
    assert_eq(valid_to, Some("2028-12-01"))
  }
}

///|
test "fact validity survives export import and jsonl import" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.put_fact(
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_from="2026-11-01",
      valid_to="2026-12-01",
    ),
  )
  let _ = expect(box.put_fact("repo:loombot", "license", "MIT"))
  let text = box.export_text()
  let restored = expect(@loomdb.import_box(text, "agent:copy"))
  let _ = expect(restored.set_now("2026-12-02"))
  let context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].predicate, "license")
  let history = expect(
    restored.context("agent:copy", "issue-42", as_of="2026-11-15"),
  )
  assert_eq(history.facts.length(), 2)
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  let _ = expect(jsonl.set_now("2026-12-02"))
  assert_eq(expect(jsonl.context("agent:copy", "issue-42")).facts.length(), 1)
  assert_eq(
    expect(jsonl.context("agent:copy", "issue-42", as_of="2026-11-15")).facts.length(),
    2,
  )
}

///|
test "fact validity survives compaction and loombox round trip" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.put_fact("repo:loombot", "buildTool", "pnpm", valid_to="2026-12-01"),
  )
  let _ = expect(
    box.put_fact(
      "repo:loombot",
      "testCommand",
      "pnpm test",
      valid_to="2027-01-01",
    ),
  )
  let _ = expect(box.set_now("2026-12-02"))
  let before_hash = box.state_hash()
  let report = expect(box.compact())
  assert_eq(report.removed, 2)
  assert_eq(box.stored_event_count(), 0)
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(box.context("agent:planner", "issue-42"))
  assert_eq(compacted.facts.length(), 1)
  assert_eq(compacted.facts[0].predicate, "testCommand")
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  let _ = expect(restored.set_now("2026-12-02"))
  let restored_context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(restored_context.facts.length(), 1)
  assert_eq(restored_context.facts[0].predicate, "testCommand")
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  let _ = expect(unpacked.set_now("2026-12-02"))
  assert_eq(
    expect(unpacked.context("agent:copy", "issue-42")).facts.length(),
    1,
  )
}

///|
test "retracted fact stays hidden even inside its validity range" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.put_fact(
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_from="2026-11-01",
      valid_to="2026-12-01",
    ),
  )
  let _ = expect(box.retract_fact("repo:loombot", "buildTool"))
  let _ = expect(box.set_now("2026-11-15"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).facts.length(), 0)
  assert_eq(
    expect(box.context("agent:planner", "issue-42", as_of="2026-11-15")).facts.length(),
    0,
  )
}

///|
test "fact validity rejects malformed dates" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let bad_month = box
    .put_fact("repo:loombot", "buildTool", "pnpm", valid_to="2026-13-01")
    .unwrap_err()
  assert_eq(bad_month.code(), "E_INVALID_DATE")
  let bad_day = box
    .put_fact("repo:loombot", "buildTool", "pnpm", valid_from="2026-02-32")
    .unwrap_err()
  assert_eq(bad_day.code(), "E_INVALID_DATE")
  let bad_shape = box
    .put_fact("repo:loombot", "buildTool", "pnpm", valid_from="2026/12/01")
    .unwrap_err()
  assert_eq(bad_shape.code(), "E_INVALID_DATE")
  let reversed = box
    .put_fact(
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_from="2026-12-02",
      valid_to="2026-12-01",
    )
    .unwrap_err()
  assert_eq(reversed.code(), "E_INVALID_DATE")
  let bad_now = box.set_now("2026-1-1").unwrap_err()
  assert_eq(bad_now.code(), "E_INVALID_DATE")
  let bad_as_of = box
    .context("agent:a", "issue-42", as_of="not-a-date")
    .unwrap_err()
  assert_eq(bad_as_of.code(), "E_INVALID_DATE")
  let missing = @loomdb.new_store()
    .set_now("issue-404", "2026-12-01")
    .unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}

///|
test "fact validity event round trips through jsonl export" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    box.put_fact(
      "repo:loombot",
      "buildTool",
      "pnpm",
      valid_from="2026-11-01",
      valid_to="2026-12-01",
    ),
  )
  let jsonl = box.export_events_jsonl()
  assert_true(jsonl.contains("\"validFrom\":\"2026-11-01\""))
  assert_true(jsonl.contains("\"validTo\":\"2026-12-01\""))
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "issue-42", agent_id="agent:copy"),
  )
  assert_eq(restored.state_hash(), box.state_hash())
  let _ = expect(restored.set_now("2026-11-15"))
  let fact = expect(restored.context("agent:copy", "issue-42")).facts[0]
  assert_eq(fact.event_id, event.id)
  assert_eq(fact.valid_from, Some("2026-11-01"))
  assert_eq(fact.valid_to, Some("2026-12-01"))
}
