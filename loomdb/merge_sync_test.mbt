///|
test "version vector and delta sync report agent clocks" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let vector = box.version_vector()
  assert_eq(vector.length(), 1)
  assert_eq(vector[0].agent, "agent:planner")
  assert_eq(vector[0].clock, 2)
  let partial : Array[@loomdb.VersionEntry] = [
    { agent: "agent:planner", clock: 1, },
  ]
  let delta = box.delta_sync(partial)
  assert_eq(delta.length(), 1)
  assert_eq(delta[0].clock, 2)
  assert_eq(box.delta_sync([]).length(), 2)
}

///|
test "merge is commutative and conflict log keeps old field values" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.set_task("issue-42", "status", "in_progress"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  assert_eq(forward.state_hash(), backward.state_hash())
  assert_eq(
    expect(forward.context("agent:observer", "issue-42")).status,
    "blocked",
  )
  let conflicts = forward.conflict_log()
  assert_eq(conflicts.length(), 1)
  assert_eq(conflicts[0].kind, "field")
  assert_eq(conflicts[0].key, "status")
  assert_eq(conflicts[0].old_value, "in_progress")
  assert_eq(conflicts[0].new_value, "blocked")
}

///|
test "three way merge keeps changes from both sides" {
  let base = expect(@loomdb.create_box("issue-42", agent_id="agent:base"))
  let _ = expect(base.set_task("issue-42", "status", "in_progress"))
  let a = expect(@loomdb.import_box(base.export_text(), "agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))
  let b = expect(@loomdb.import_box(base.export_text(), "agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let merged = expect(@loomdb.merge_three_way(base, a, b))
  let context = expect(merged.context("agent:observer", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].subject, "repo")
  assert_eq(context.facts[0].object, "pnpm")
  let missing = expect(@loomdb.create_box("issue-42", agent_id="agent:other"))
  let _ = expect(missing.set_task("issue-42", "owner", "agent:other"))
  assert_eq(
    @loomdb.merge_three_way(missing, a, b).unwrap_err().code(),
    "E_IMPORT_FAILED",
  )
}

///|
test "multi value register shows every candidate" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_merge_strategy("status", "mvr"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let candidates = expect(box.merge_candidates("status"))
  assert_eq(candidates.length(), 2)
  assert_eq(candidates[0].value, "in_progress")
  assert_eq(candidates[1].value, "blocked")
  let context = expect(box.context("agent:planner", "issue-42"))
  let mut status_values = 0
  for field in context.fields {
    if field.field == "status" {
      status_values = status_values + 1
    }
  }
  assert_eq(status_values, 2)
}

///|
test "counter increments converge across merge" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.increment("runs"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.increment("runs"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let context = expect(merged.context("agent:observer", "issue-42"))
  let mut runs = ""
  for field in context.fields {
    if field.field == "runs" {
      runs = field.value
    }
  }
  assert_eq(runs, "2")
  assert_eq(expect(merged.merge_candidates("runs")).length(), 1)
  assert_eq(expect(merged.merge_candidates("runs"))[0].value, "2")
}

///|
test "event signatures detect tampering" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let signature = @loomdb.sign_event(event, "secret")
  assert_true(@loomdb.verify_event(event, signature, "secret"))
  assert_false(@loomdb.verify_event(event, signature, "other-secret"))
  let tampered : @loomdb.Event = {
    id: event.id,
    author: event.author,
    clock: event.clock,
    kind: FactSet("repo", "buildTool", "npm", None, None, None, None),
  }
  assert_false(@loomdb.verify_event(tampered, signature, "secret"))
}

///|
test "event pack is compact and round trips by hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let events = box.delta_sync([])
  let pack = @loomdb.pack_events(events)
  assert_true(pack.packed_size < pack.original_size)
  let unpacked = expect(@loomdb.unpack_events(pack))
  assert_eq(unpacked.length(), events.length())
  let repacked = @loomdb.pack_events(unpacked)
  assert_eq(repacked.hash, pack.hash)
}

///|
test "strategies and counters survive export compaction jsonl and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.increment("runs"))
  let _ = expect(box.increment("runs"))
  let _ = expect(box.set_merge_strategy("status", "mvr"))
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  let _ = expect(box.compact())
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(compacted.state_hash(), before_hash)
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.state_hash(), before_hash)
  let mut runs = ""
  for field in expect(packed.context("agent:copy", "issue-42")).fields {
    if field.field == "runs" {
      runs = field.value
    }
  }
  assert_eq(runs, "2")
}

///|
test "store sync wrappers cover queries and missing tasks" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_merge_strategy("issue-42", "status", "mvr"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  assert_eq(expect(store.merge_candidates("issue-42", "status")).length(), 2)
  let _ = expect(store.increment("issue-42", "runs"))
  assert_eq(expect(store.version_vector("issue-42")).length(), 1)
  assert_eq(
    expect(store.delta_sync("issue-42", [])).length(),
    box.delta_sync([]).length(),
  )
  assert_eq(expect(store.conflict_log("issue-42")).length(), 1)
  assert_eq(
    store.set_merge_strategy("issue-404", "status", "mvr").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.increment("issue-404", "runs").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.merge_candidates("issue-404", "status").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.version_vector("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.delta_sync("issue-404", []).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.conflict_log("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store
    .merge_three_way("issue-404", "issue-42", "issue-42")
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
test "merge helpers validate strategies and counters" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.set_merge_strategy("status", "nope").unwrap_err().code(),
    "E_INVALID_MERGE_STRATEGY",
  )
  assert_eq(
    box.set_merge_strategy(" ", "lww").unwrap_err().code(),
    "E_EMPTY_FIELD",
  )
  assert_eq(
    box.increment("runs", amount=0).unwrap_err().code(),
    "E_INVALID_INCREMENT",
  )
  assert_eq(
    box.merge_candidates("missing").unwrap_err().code(),
    "E_FIELD_NOT_FOUND",
  )
}
