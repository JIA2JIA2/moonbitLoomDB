///|
fn[T] expect(result : Result[T, @loomdb.LoomError]) -> T {
  match result {
    Ok(value) => value
    Err(error) => abort(error.code())
  }
}

///|
test "R-01 create empty box has stable hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let other = expect(@loomdb.create_box("issue-42", agent_id="agent:reviewer"))
  assert_eq(box.task_id(), "issue-42")
  assert_eq(box.agent_id(), "agent:planner")
  assert_eq(box.event_count(), 0)
  assert_eq(box.state_hash(), "sha256:" + "0".repeat(64))
  assert_eq(box.state_hash(), other.state_hash())
}

///|
test "acceptance: two agents fix issue-42" {
  let planner = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(planner.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(planner.put_fact("repo:loombot", "testCommand", "pnpm test"))
  let _ = expect(
    planner.add_decision(
      "issue-42 先做什么", "先补回归测试", "先锁住失败行为",
    ),
  )
  let reviewer = expect(
    @loomdb.create_box("issue-42", agent_id="agent:reviewer"),
  )
  let _ = expect(
    reviewer.add_observation(
      "pnpm test",
      "failed",
      "pnpm test 失败，3 failed",
      task_id="issue-42",
    ),
  )
  let _ = expect(reviewer.set_task("issue-42", "status", "blocked"))
  let forward = expect(@loomdb.merge_to_box(planner, reviewer))
  let backward = expect(@loomdb.merge_to_box(reviewer, planner))
  let context = expect(forward.context("agent:reviewer", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.fields.length(), 1)
  assert_eq(context.fields[0].field, "status")
  assert_eq(context.fields[0].value, "blocked")
  assert_eq(context.facts.length(), 2)
  assert_eq(context.decisions.length(), 1)
  assert_eq(context.observations.length(), 1)
  assert_eq(context.blocked_reasons.length(), 1)
  assert_true(context.current_decision is Some(_))
  let explanation = expect(forward.why("issue-42", "status"))
  assert_eq(explanation.value, Some("blocked"))
  assert_eq(explanation.chain.length(), 3)
  assert_eq(explanation.chain[0].kind, "decision")
  assert_eq(explanation.chain[1].kind, "observation")
  assert_eq(explanation.chain[2].kind, "event")
  assert_eq(explanation.chain[2].text, "set status=blocked")
  let actions = expect(forward.next("agent:reviewer", "issue-42"))
  assert_eq(actions.length(), 1)
  assert_eq(actions[0].description, "write regression test for issue-42")
  assert_eq(forward.state_hash(), backward.state_hash())
  assert_eq(forward.state_hash().length(), 71)
  assert_true(forward.state_hash().has_prefix("sha256:"))
}

///|
test "R-02 R-09 conflicting facts are deterministic and commutative" {
  let a = expect(@loomdb.create_box("issue-7", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo:loom", "buildTool", "npm"))
  let b = expect(@loomdb.create_box("issue-7", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo:loom", "buildTool", "pnpm"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  assert_eq(ab.state_hash(), ba.state_hash())
  let context = expect(ab.context("agent:a", "issue-7"))
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].object, "pnpm")
}

///|
test "R-03 task fields are updated independently" {
  let box = expect(@loomdb.create_box("issue-3", agent_id="agent:x"))
  let _ = expect(box.set_task("issue-3", "owner", "agent:x"))
  let _ = expect(box.set_task("issue-3", "status", "blocked"))
  let context = expect(box.context("agent:x", "issue-3"))
  assert_eq(context.status, "blocked")
  assert_eq(context.owner, Some("agent:x"))
}

///|
test "R-04 decisions keep history and expose current decision" {
  let box = expect(@loomdb.create_box("issue-8", agent_id="agent:x"))
  let first = expect(box.add_decision("下一步", "先补文档", "成本低"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(
    box.add_decision(
      "下一步",
      "先补回归测试",
      "风险高",
      supersedes=first_id,
    ),
  )
  let context = expect(box.context("agent:x", "issue-8"))
  assert_eq(context.decisions.length(), 2)
  let current = match context.current_decision {
    Some(decision) => decision
    None => abort("missing current decision")
  }
  assert_eq(current.choice, "先补回归测试")
  assert_true(context.decisions[0].superseded_by is Some(_))
}

///|
test "R-05 observations are append only" {
  let box = expect(@loomdb.create_box("issue-9", agent_id="agent:x"))
  let first = expect(
    box.add_observation("pnpm test", "failed", "3 failed", task_id="issue-9"),
  )
  let second = expect(
    box.add_observation("pnpm test", "passed", "all passed", task_id="issue-9"),
  )
  assert_true(first.id != second.id)
  let context = expect(box.context("agent:x", "issue-9"))
  assert_eq(context.observations.length(), 2)
  assert_eq(context.observations[0].summary, "3 failed")
  assert_eq(context.observations[1].summary, "all passed")
}

///|
test "R-10 export and import round trip" {
  let box = expect(@loomdb.create_box("issue-10", agent_id="agent:x"))
  let _ = expect(box.put_fact("repo:loom", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-10", "status", "blocked"))
  let text = box.export_text()
  let restored = expect(@loomdb.import_box(text, "agent:copy"))
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_text(), text)
  let context = expect(restored.context("agent:copy", "issue-10"))
  assert_eq(context.status, "blocked")
}

///|
test "R-11 R-12 replay and snapshot agree" {
  let box = expect(@loomdb.create_box("issue-11", agent_id="agent:x"))
  let _ = expect(box.put_fact("repo:loom", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-11", "status", "blocked"))
  let events = box.events()
  let replayed = expect(box.at_event(events[0].id))
  assert_eq(replayed.event_count(), 1)
  let restored = expect(@loomdb.restore_snapshot(box.snapshot(), "agent:y"))
  assert_eq(restored.state_hash(), box.state_hash())
  let replayed_again = expect(restored.at_event(events[0].id))
  assert_eq(replayed_again.state_hash(), replayed.state_hash())
}

///|
test "N-03 merge is associative and idempotent" {
  let a = expect(@loomdb.create_box("issue-12", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo:loom", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-12", agent_id="agent:b"))
  let _ = expect(
    b.add_observation("pnpm test", "failed", "3 failed", task_id="issue-12"),
  )
  let c = expect(@loomdb.create_box("issue-12", agent_id="agent:c"))
  let _ = expect(c.set_task("issue-12", "status", "blocked"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let bc = expect(@loomdb.merge_to_box(b, c))
  let left = expect(@loomdb.merge_to_box(ab, c))
  let right = expect(@loomdb.merge_to_box(a, bc))
  assert_eq(left.state_hash(), right.state_hash())
  let report = expect(@loomdb.merge_boxes(left, left))
  assert_eq(report.added, 0)
  assert_eq(report.state_hash, left.state_hash())
}

///|
test "N-08 errors expose stable codes" {
  let empty = @loomdb.create_box("").unwrap_err()
  assert_eq(empty.code(), "E_EMPTY_TASK_ID")
  let box = expect(@loomdb.create_box("issue-13", agent_id="agent:x"))
  let mismatch = box.set_task("other", "status", "blocked").unwrap_err()
  assert_eq(mismatch.code(), "E_TASK_MISMATCH")
  let missing = box.why("issue-13", "status").unwrap_err()
  assert_eq(missing.code(), "E_FIELD_NOT_FOUND")
  // 跨 taskId merge 现在自动 rewrite task kind 字段（不再报 TaskMismatch）
  let other = expect(@loomdb.create_box("issue-14"))
  let report = expect(@loomdb.merge_boxes(box, other))
  assert_eq(report.state_hash, box.state_hash())  // merge 结果确定
  let import_error = @loomdb.import_box("not-a-snapshot", "agent:x").unwrap_err()
  assert_eq(import_error.code(), "E_IMPORT_FAILED")
}

///|
test "list boxes hides archived boxes by default" {
  let store = @loomdb.new_store()
  let issue42 = expect(store.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(issue42.put_fact("repo:loom", "buildTool", "pnpm"))
  let issue43 = expect(store.create_box("issue-43", agent_id="agent:b"))
  let _ = expect(issue43.set_task("issue-43", "status", "blocked"))
  let _ = expect(store.archive_box("issue-43"))
  assert_eq(store.box_count(), 2)
  let active = store.list_boxes()
  assert_eq(active.length(), 1)
  assert_eq(active[0].display(), "issue-42 active")
  let all = store.list_boxes(include_archived=true)
  assert_eq(all.length(), 2)
  assert_eq(all[0].display(), "issue-42 active")
  assert_eq(all[1].display(), "issue-43 archived")
  assert_true(store.has_box("issue-42"))
  let reopened = match store.box("issue-42") {
    Some(box) => box
    None => abort("missing issue-42")
  }
  let context = expect(reopened.context("agent:a", "issue-42"))
  assert_eq(context.facts.length(), 1)
}

///|
test "store lifecycle errors use stable codes" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42"))
  let duplicate = store.create_box("issue-42").unwrap_err()
  assert_eq(duplicate.code(), "E_BOX_EXISTS")
  let missing = store.archive_box("issue-404").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}

///|
test "archived boxes stay exportable" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo:loom", "buildTool", "pnpm"))
  let before = box.export_text()
  let _ = expect(store.archive_box("issue-42"))
  assert_eq(store.list_boxes().length(), 0)
  assert_eq(store.list_boxes(include_archived=true).length(), 1)
  let exported = expect(store.export_box("issue-42"))
  assert_eq(exported, before)
  let restored = expect(@loomdb.import_box(exported, "agent:copy"))
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "template box prepopulates slots" {
  let box = expect(
    @loomdb.create_box("issue-42", template="bugfix", agent_id="agent:a"),
  )
  assert_eq(box.template(), Some("bugfix"))
  let slots = box.slots()
  assert_eq(slots.length(), 4)
  assert_eq(slots[0].kind, "field")
  assert_eq(slots[0].name, "status")
  assert_eq(slots[1].name, "owner")
  assert_eq(slots[2].kind, "decision")
  assert_eq(slots[3].kind, "observation")
  let context = expect(box.context("agent:a", "issue-42"))
  assert_eq(context.template, Some("bugfix"))
  assert_eq(context.slots.length(), 4)
  assert_eq(context.status, "open")
  assert_true(context.owner is None)
  let positional = expect(@loomdb.create_templated_box("issue-43", "bugfix"))
  assert_eq(positional.template(), Some("bugfix"))
}

///|
test "unknown template is rejected" {
  let error = @loomdb.create_box("issue-42", template="nope").unwrap_err()
  assert_eq(error.code(), "E_UNKNOWN_TEMPLATE")
}

///|
test "merge rejects template mismatch" {
  let a = expect(@loomdb.create_box("issue-42", template="bugfix"))
  let b = expect(@loomdb.create_box("issue-42"))
  let report = @loomdb.merge_boxes(a, b).unwrap_err()
  assert_eq(report.code(), "E_TEMPLATE_MISMATCH")
  let merged = @loomdb.merge_to_box(a, b).unwrap_err()
  assert_eq(merged.code(), "E_TEMPLATE_MISMATCH")
}

///|
test "template survives export and import" {
  let box = expect(
    @loomdb.create_box("issue-42", template="bugfix", agent_id="agent:a"),
  )
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.template(), Some("bugfix"))
  assert_eq(restored.slots().length(), 4)
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "store supports template box creation" {
  let store = @loomdb.new_store()
  let box = expect(
    store.create_templated_box("issue-42", "bugfix", agent_id="agent:a"),
  )
  assert_eq(box.template(), Some("bugfix"))
  assert_eq(store.list_boxes().length(), 1)
}

///|
test "fork inherits state and stays independent" {
  let original = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(original.put_fact("repo:loom", "buildTool", "pnpm"))
  let _ = expect(original.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    original.add_decision("下一步", "先补回归测试", "风险高"),
  )
  let _ = expect(
    original.add_observation(
      "pnpm test",
      "failed",
      "3 failed",
      task_id="issue-42",
    ),
  )
  let forked = expect(original.fork("issue-43"))
  assert_eq(forked.task_id(), "issue-43")
  let inherited = expect(forked.context("agent:a", "issue-43"))
  assert_eq(inherited.status, "blocked")
  assert_eq(inherited.facts.length(), 1)
  assert_eq(inherited.decisions.length(), 1)
  assert_eq(inherited.observations.length(), 1)
  assert_eq(inherited.observations[0].task_id, "issue-43")
  let _ = expect(forked.put_fact("repo:loom", "buildTool", "npm"))
  let _ = expect(forked.set_task("issue-43", "status", "open"))
  let original_context = expect(original.context("agent:a", "issue-42"))
  assert_eq(original_context.status, "blocked")
  assert_eq(original_context.facts[0].object, "pnpm")
  let forked_context = expect(forked.context("agent:a", "issue-43"))
  assert_eq(forked_context.status, "open")
  assert_eq(forked_context.facts[0].object, "npm")
  assert_true(original.state_hash() != forked.state_hash())
}

///|
test "fork rejects same task and existing targets" {
  let box = expect(@loomdb.create_box("issue-42"))
  let same = box.fork("issue-42").unwrap_err()
  assert_eq(same.code(), "E_TASK_MISMATCH")
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42"))
  let _ = expect(store.create_box("issue-43"))
  let existing = store.fork_box("issue-42", "issue-43").unwrap_err()
  assert_eq(existing.code(), "E_BOX_EXISTS")
  let missing = store.fork_box("issue-404", "issue-44").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}

///|
test "store fork registers active box and inherits template" {
  let store = @loomdb.new_store()
  let original = expect(
    store.create_templated_box("issue-42", "bugfix", agent_id="agent:a"),
  )
  let _ = expect(original.put_fact("repo:loom", "buildTool", "pnpm"))
  let forked = expect(store.fork_box("issue-42", "issue-43"))
  assert_eq(store.box_count(), 2)
  assert_eq(store.list_boxes().length(), 2)
  assert_eq(forked.task_id(), "issue-43")
  assert_eq(forked.template(), Some("bugfix"))
  assert_eq(forked.slots().length(), 4)
  let context = expect(forked.context("agent:a", "issue-43"))
  assert_eq(context.facts.length(), 1)
}

///|
test "export events produces one jsonl line per event" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:a"))
  for i in 0..<4 {
    let _ = expect(box.put_fact("repo", "field" + i.to_string(), "value"))
  }
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.add_decision("q1", "c1", "r1"))
  let _ = expect(box.add_decision("q2", "c2", "r2"))
  for i in 0..<5 {
    let _ = expect(
      box.add_observation(
        "tool",
        "failed",
        "summary" + i.to_string(),
        task_id="issue-42",
      ),
    )
  }
  assert_eq(box.event_count(), 12)
  let jsonl = box.export_events_jsonl()
  let lines : Array[String] = []
  for line in jsonl.split("\n") {
    let text = line.to_owned()
    if !text.is_empty() {
      lines.push(text)
    }
  }
  assert_eq(lines.length(), 12)
  for line in lines {
    let _ = @json.parse(line)
  }
  assert_true(lines[0].has_prefix("{\"id\":\""))
  assert_true(lines[0].has_suffix("}"))
  assert_true(lines[0].contains("\"kind\":\"fact\""))
  let exported = expect(store.export_events("issue-42"))
  assert_eq(exported, jsonl)
  let missing = store.export_events("issue-404").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}

///|
test "export events escapes json strings" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.add_decision("q \"quoted\"", "line\nbreak", "back\\slash"))
  let jsonl = box.export_events_jsonl()
  assert_true(jsonl.contains("\\\"quoted\\\""))
  assert_true(jsonl.contains("line\\nbreak"))
  assert_true(jsonl.contains("back\\\\slash"))
  let _ = @json.parse(jsonl)
}

///|
test "exported events are deterministic across merges" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  assert_eq(ab.export_events_jsonl(), ba.export_events_jsonl())
}
