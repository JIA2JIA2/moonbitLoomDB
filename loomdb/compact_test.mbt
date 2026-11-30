///|
fn fill_box(box : @loomdb.Box, count : Int32) -> Unit {
  for i in 0..<count {
    let _ = expect(
      box.put_fact("repo", "f" + i.to_string(), "v" + i.to_string()),
    )
  }
}

///|
test "compact at E12 drops old events and keeps state hash" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  fill_box(box, 20)
  let before_hash = box.state_hash()
  assert_eq(box.event_count(), 20)
  let report = expect(store.compact("issue-42", at="E12"))
  assert_eq(report.task_id, "issue-42")
  assert_eq(report.at, "agent:a#12")
  assert_eq(report.removed, 12)
  assert_eq(report.kept, 8)
  assert_eq(report.stored_event_count, 8)
  assert_eq(report.event_count, 20)
  assert_eq(report.state_hash, before_hash)
  let stored = match store.box("issue-42") {
    Some(value) => value
    None => abort("missing compacted box")
  }
  assert_eq(stored.stored_event_count(), 8)
  assert_eq(stored.event_count(), 20)
  assert_eq(stored.clock(), 20)
  assert_eq(stored.state_hash(), before_hash)
  let context = expect(stored.context("agent:copy", "issue-42"))
  assert_eq(context.facts.length(), 20)
}

///|
test "compact without at drops all events and replays new ones" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  fill_box(box, 5)
  let before_hash = box.state_hash()
  let report = expect(store.compact("issue-42"))
  assert_eq(report.removed, 5)
  assert_eq(report.kept, 0)
  assert_eq(report.stored_event_count, 0)
  assert_eq(report.event_count, 5)
  assert_eq(report.state_hash, before_hash)
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  assert_eq(box.event_count(), 6)
  assert_eq(box.stored_event_count(), 1)
  assert_true(box.state_hash() != before_hash)
  let context = expect(box.context("agent:copy", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.facts.length(), 5)
}

///|
test "compact survives snapshot export and import" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  fill_box(box, 20)
  let before_hash = box.state_hash()
  let _ = expect(store.compact("issue-42", at="E12"))
  let text = box.export_text()
  assert_true(text.contains("base|12|"))
  let restored = expect(@loomdb.import_box(text, "agent:copy"))
  assert_eq(restored.stored_event_count(), 8)
  assert_eq(restored.event_count(), 20)
  assert_eq(restored.state_hash(), before_hash)
  let context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(context.facts.length(), 20)
}

///|
test "compact survives loombox pack and unpack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  fill_box(box, 20)
  let before_hash = box.state_hash()
  let _ = expect(box.compact(at="E12"))
  let pack = box.pack()
  let restored = expect(@loomdb.unpack_box(pack.content, agent_id="agent:copy"))
  assert_eq(restored.stored_event_count(), 8)
  assert_eq(restored.event_count(), 20)
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(restored.export_text(), box.export_text())
}

///|
test "compact keeps snapshots and restore consistent" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  fill_box(box, 20)
  let before_hash = box.state_hash()
  let _ = expect(store.compact("issue-42", at="E12"))
  let full = expect(store.snapshot("issue-42"))
  assert_eq(full.event_count, 20)
  assert_eq(full.position, 20)
  assert_eq(full.state_hash, before_hash)
  let restored = expect(full.restore(agent_id="agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).facts.length(),
    20,
  )
  let at_thirteen = expect(store.snapshot("issue-42", at="E13"))
  assert_eq(at_thirteen.position, 13)
  assert_eq(at_thirteen.event_count, 13)
  let cut = expect(store.box("issue-42").unwrap().at_event("agent:a#13"))
  assert_eq(at_thirteen.state_hash, cut.state_hash())
  let removed = store.snapshot("issue-42", at="E12").unwrap_err()
  assert_eq(removed.code(), "E_UNKNOWN_EVENT")
}

///|
test "compact fork keeps rewritten task identity" {
  let full = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(full.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(full.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    full.add_observation("pnpm test", "failed", "3 failed", task_id="issue-42"),
  )
  let _ = expect(full.add_decision("next", "fix", "tests first"))
  let compacted = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(compacted.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(compacted.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    compacted.add_observation(
      "pnpm test",
      "failed",
      "3 failed",
      task_id="issue-42",
    ),
  )
  let _ = expect(compacted.add_decision("next", "fix", "tests first"))
  let _ = expect(compacted.compact())
  let expected = expect(full.fork("issue-43"))
  let forked = expect(compacted.fork("issue-43"))
  assert_eq(forked.task_id(), "issue-43")
  assert_eq(forked.state_hash(), expected.state_hash())
  let context = expect(forked.context("agent:a", "issue-43"))
  let mut status : String? = None
  for field in context.fields {
    if field.field == "status" {
      status = Some(field.value)
    }
  }
  assert_eq(status, Some("blocked"))
  assert_eq(context.observations.length(), 1)
  assert_eq(context.observations[0].task_id, "issue-43")
}

///|
test "compact rejects invalid event points and missing boxes" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  fill_box(box, 3)
  let missing = store.compact("issue-404").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
  let too_far = store.compact("issue-42", at="E4").unwrap_err()
  assert_eq(too_far.code(), "E_UNKNOWN_EVENT")
  let zero = store.compact("issue-42", at="E0").unwrap_err()
  assert_eq(zero.code(), "E_UNKNOWN_EVENT")
  let unknown = store.compact("issue-42", at="agent:a#99").unwrap_err()
  assert_eq(unknown.code(), "E_UNKNOWN_EVENT")
  let _ = expect(store.compact("issue-42", at="E2"))
  let dropped = store.compact("issue-42", at="E2").unwrap_err()
  assert_eq(dropped.code(), "E_UNKNOWN_EVENT")
}

///|
test "compact empty box is a no-op" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42"))
  let report = expect(store.compact("issue-42"))
  assert_eq(report.removed, 0)
  assert_eq(report.kept, 0)
  assert_eq(report.event_count, 0)
  assert_eq(report.state_hash, "sha256:" + "0".repeat(64))
}

///|
test "merge rejects compacted source box" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let _ = expect(b.compact())
  let error = @loomdb.merge_to_box(a, b).unwrap_err()
  assert_eq(error.code(), "E_COMPACTED_SOURCE")
  let merge_error = @loomdb.merge_boxes(a, b).unwrap_err()
  assert_eq(merge_error.code(), "E_COMPACTED_SOURCE")
}

///|
test "compact shrinks repeated fact history" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<12 {
    let _ = expect(box.put_fact("repo", "buildTool", "v" + i.to_string()))
  }
  let before_hash = box.state_hash()
  let before_size = box.export_text().length()
  let report = expect(box.compact())
  assert_eq(report.removed, 12)
  assert_eq(box.stored_event_count(), 0)
  assert_eq(box.event_count(), 12)
  assert_eq(box.state_hash(), before_hash)
  assert_true(box.export_text().length() < before_size)
  let context = expect(box.context("agent:copy", "issue-42"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "v11")
}
