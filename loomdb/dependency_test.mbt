///|
test "add dependency records it in context" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(store.add_dep("issue-42", "observation:o23"))
  let kind = match event.kind {
    DependencyAdded(task_id, dependency) => {
      assert_eq(task_id, "issue-42")
      assert_eq(dependency, "observation:o23")
      "dep"
    }
    _ => abort("expected dependency event")
  }
  assert_eq(kind, "dep")
  assert_eq(box.dependencies(), ["observation:o23"])
  assert_eq(expect(store.dependencies("issue-42")), ["observation:o23"])
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.dependencies.length(), 1)
  assert_eq(context.dependencies[0].dependency, "observation:o23")
  assert_eq(context.dependencies[0].event_id, event.id)
}

///|
test "dependencies are sorted and removable" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.add_dep("issue-42", "observation:o23"))
  let _ = expect(store.add_dep("issue-42", "decision:d1"))
  let _ = expect(store.add_dep("issue-42", "task:t1"))
  assert_eq(box.dependencies(), ["task:t1", "decision:d1", "observation:o23"])
  let _ = expect(store.remove_dep("issue-42", "observation:o23"))
  assert_eq(box.dependencies(), ["task:t1", "decision:d1"])
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.dependencies.length(), 2)
  assert_eq(context.dependencies[0].dependency, "task:t1")
  assert_eq(context.dependencies[1].dependency, "decision:d1")
}

///|
test "adding the same dependency keeps a single entry" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_dep("issue-42", "observation:o23"))
  let second = expect(box.add_dep("issue-42", "observation:o23"))
  assert_true(second.clock > first.clock)
  assert_eq(box.dependencies(), ["observation:o23"])
  assert_eq(box.event_count(), 2)
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).dependencies[0].event_id,
    second.id,
  )
}

///|
test "removing an unknown dependency is a no-op" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_dep("issue-42", "observation:o23"))
  let _ = expect(box.remove_dep("issue-42", "observation:o99"))
  assert_eq(box.dependencies(), ["observation:o23"])
  assert_eq(box.event_count(), 2)
}

///|
test "dependencies merge across boxes" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.add_dep("issue-42", "observation:o23"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.add_dep("issue-42", "decision:d1"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  for merged in [ab, ba] {
    assert_eq(merged.dependencies(), ["decision:d1", "observation:o23"])
    assert_eq(
      expect(merged.context("agent:observer", "issue-42")).dependencies.length(),
      2,
    )
  }
}

///|
test "dependencies survive export jsonl compaction and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_dep("issue-42", "observation:o23"))
  let _ = expect(box.add_dep("issue-42", "decision:d1"))
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(restored.dependencies(), ["decision:d1", "observation:o23"])
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.dependencies(), ["decision:d1", "observation:o23"])
  let report = expect(box.compact())
  assert_eq(report.removed, 2)
  assert_eq(box.state_hash(), before_hash)
  assert_eq(box.dependencies(), ["decision:d1", "observation:o23"])
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(compacted.dependencies(), ["decision:d1", "observation:o23"])
  let unpacked = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(unpacked.state_hash(), before_hash)
  assert_eq(unpacked.dependencies(), ["decision:d1", "observation:o23"])
  let _ = expect(box.add_dep("issue-42", "observation:o99"))
  assert_eq(box.dependencies(), [
    "decision:d1", "observation:o23", "observation:o99",
  ])
}

///|
test "dependencies survive fork with task rewrite" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_dep("issue-42", "observation:o23"))
  let forked = expect(box.fork("issue-43"))
  assert_eq(forked.dependencies(), ["observation:o23"])
  let event = forked.events()[0]
  match event.kind {
    DependencyAdded(task_id, dependency) => {
      assert_eq(task_id, "issue-43")
      assert_eq(dependency, "observation:o23")
    }
    _ => abort("expected dependency event")
  }
}

///|
test "dependency methods validate inputs" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let empty = store.add_dep("issue-42", " ").unwrap_err()
  assert_eq(empty.code(), "E_EMPTY_DEPENDENCY")
  let missing = store.add_dep("issue-404", "observation:o23").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let mismatch = box.add_dep("issue-43", "observation:o23").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
  let remove_missing = store
    .remove_dep("issue-404", "observation:o23")
    .unwrap_err()
  assert_eq(remove_missing.code(), "E_TASK_NOT_FOUND")
  let list_missing = store.dependencies("issue-404").unwrap_err()
  assert_eq(list_missing.code(), "E_TASK_NOT_FOUND")
  assert_eq(box.dependencies(), [])
}
