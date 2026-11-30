///|
test "pack box generates issue-42 loombox share file" {
  let store = @loomdb.new_store()
  let box = expect(
    store.create_box("issue-42", template="bugfix", agent_id="agent:planner"),
  )
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    box.add_decision(
      "issue-42 先做什么", "先补回归测试", "先锁住失败行为",
    ),
  )
  let _ = expect(
    box.add_observation(
      "pnpm test",
      "failed",
      "pnpm test 失败，3 failed",
      task_id="issue-42",
    ),
  )
  let pack = expect(store.pack_box("issue-42"))
  assert_eq(pack.file_name, "issue-42.loombox")
  assert_eq(pack.task_id, "issue-42")
  assert_eq(pack.state_hash, box.state_hash())
  assert_true(pack.content.has_prefix("LOOMBOX1\n"))
  assert_true(pack.content.contains("file|issue-42.loombox\n"))
  assert_true(pack.content.contains("task|issue-42\n"))
  assert_true(pack.content.contains("template|bugfix\n"))
  assert_true(pack.content.contains("state|" + box.state_hash() + "\n"))
  assert_true(pack.content.contains("snapshot|LOOMDB1%0Atask%7Cissue-42%0A"))
  assert_eq(pack.content, box.pack().content)
  let mut event_lines = 0
  for line in pack.content.split("\n") {
    if line.has_prefix("event|") {
      event_lines = event_lines + 1
    }
  }
  assert_eq(event_lines, box.event_count())
}

///|
test "unpack box restores snapshot and events" {
  let box = expect(
    @loomdb.create_box("issue-42", template="bugfix", agent_id="agent:a"),
  )
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.add_decision("q \"quoted\"", "line\nbreak", "back\\slash"))
  let pack = box.pack()
  let restored = expect(@loomdb.unpack_box(pack.content, agent_id="agent:copy"))
  assert_eq(restored.task_id(), "issue-42")
  assert_eq(restored.template(), Some("bugfix"))
  assert_eq(restored.slots().length(), 4)
  assert_eq(restored.event_count(), box.event_count())
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_text(), box.export_text())
  assert_eq(restored.pack().content, pack.content)
  let context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.facts.length(), 1)
}

///|
test "pack box is deterministic across merges" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  assert_eq(ab.pack().content, ba.pack().content)
  assert_eq(ab.pack().file_name, "issue-42.loombox")
}

///|
test "pack empty box round trips" {
  let box = expect(@loomdb.create_box("issue-42"))
  let pack = box.pack()
  assert_eq(pack.state_hash, "sha256:" + "0".repeat(64))
  let restored = expect(@loomdb.unpack_box(pack.content))
  assert_eq(restored.event_count(), 0)
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.pack().content, pack.content)
}

///|
test "pack sanitizes file names" {
  let box = expect(@loomdb.create_box("issue/42|x"))
  let pack = box.pack()
  assert_eq(pack.file_name, "issue_42_x.loombox")
  let restored = expect(@loomdb.unpack_box(pack.content))
  assert_eq(restored.task_id(), "issue/42|x")
}

///|
test "store pack box reports missing task" {
  let store = @loomdb.new_store()
  let missing = store.pack_box("issue-404").unwrap_err()
  assert_eq(missing.code(), "E_TASK_NOT_FOUND")
}

///|
test "unpack box rejects corrupted share files" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let pack = box.pack()
  let bad_header = @loomdb.unpack_box("LOOMBOX2\n" + pack.content).unwrap_err()
  assert_eq(bad_header.code(), "E_IMPORT_FAILED")
  let no_state = @loomdb.unpack_box(
    pack.content.replace_all(old="state|" + pack.state_hash + "\n", new=""),
  ).unwrap_err()
  assert_eq(no_state.code(), "E_IMPORT_FAILED")
  let wrong_hash = @loomdb.unpack_box(
    pack.content.replace_all(
      old="state|" + pack.state_hash,
      new="state|sha256:" + "0".repeat(64),
    ),
  ).unwrap_err()
  assert_eq(wrong_hash.code(), "E_IMPORT_FAILED")
  let bad_kind = @loomdb.unpack_box(
    pack.content.replace_all(old="\"kind\":\"fact\"", new="\"kind\":\"nope\""),
  ).unwrap_err()
  assert_eq(bad_kind.code(), "E_IMPORT_FAILED")
  let bad_snapshot = @loomdb.unpack_box(
    pack.content.replace_all(old="snapshot|LOOMDB1", new="snapshot|LOOMDB9"),
  ).unwrap_err()
  assert_eq(bad_snapshot.code(), "E_IMPORT_FAILED")
  let bad_agent = @loomdb.unpack_box(pack.content, agent_id="").unwrap_err()
  assert_eq(bad_agent.code(), "E_EMPTY_AGENT_ID")
}
