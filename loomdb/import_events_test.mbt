///|
test "import events jsonl rebuilds issue-42 with identical state hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let first = expect(
    box.add_decision(
      "issue-42 先做什么", "先补回归测试", "先锁住失败行为",
    ),
  )
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(
    box.add_decision(
      "下一步",
      "再修实现",
      "测试已就绪",
      supersedes=first_id,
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
  let jsonl = box.export_events_jsonl()
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "issue-42", agent_id="agent:copy"),
  )
  assert_eq(restored.event_count(), box.event_count())
  assert_eq(restored.clock(), box.clock())
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_events_jsonl(), jsonl)
  assert_eq(restored.export_text(), box.export_text())
  let context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.facts.length(), 1)
  assert_eq(context.decisions.length(), 2)
  assert_eq(context.observations.length(), 1)
  assert_true(context.current_decision is Some(_))
}

///|
test "import events infers task id from event stream" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let restored = expect(
    @loomdb.import_events(box.export_events_jsonl(), agent_id="agent:copy"),
  )
  assert_eq(restored.task_id(), "issue-42")
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "import events without task id needs explicit task id" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let jsonl = box.export_events_jsonl()
  let inferred = @loomdb.import_events(jsonl, agent_id="agent:copy").unwrap_err()
  assert_eq(inferred.code(), "E_IMPORT_FAILED")
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "issue-42", agent_id="agent:copy"),
  )
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "import events round trips escaped strings" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.add_decision("q \"quoted\"", "line\nbreak", "back\\slash"))
  let _ = expect(box.put_fact("repo:中文", "path", "a|b%c"))
  let jsonl = box.export_events_jsonl()
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "issue-42", agent_id="agent:copy"),
  )
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.export_events_jsonl(), jsonl)
}

///|
test "import events keeps template slots" {
  let box = expect(
    @loomdb.create_box("issue-42", template="bugfix", agent_id="agent:a"),
  )
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let restored = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
      template="bugfix",
    ),
  )
  assert_eq(restored.template(), Some("bugfix"))
  assert_eq(restored.slots().length(), 4)
  assert_eq(restored.state_hash(), box.state_hash())
}

///|
test "import empty jsonl with explicit task id rebuilds empty box" {
  let restored = expect(@loomdb.import_events_jsonl("", "issue-42"))
  assert_eq(restored.event_count(), 0)
  assert_eq(restored.state_hash(), "sha256:" + "0".repeat(64))
}

///|
test "import events rejects malformed and mismatched data" {
  // D2 WAL 尾部截断容忍：**尾部**破损行（无尾换行 + JSON 不可解析）视为
  // 断电撕裂跳过——完整 JSON 的语义错误即使位于尾部仍硬失败
  let tail_torn = @loomdb.import_events_jsonl("not json", "issue-42")
  assert_true(tail_torn is Ok(_))
  // 中间位置破损行仍拒绝（数据损坏不得静默跳过）
  let mid_broken = @loomdb.import_events_jsonl(
    "not json\n{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o\"}",
    "issue-42",
  ).unwrap_err()
  assert_eq(mid_broken.code(), "E_IMPORT_FAILED")
  let missing_field = @loomdb.import_events_jsonl(
    "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\"}", "issue-42",
  ).unwrap_err()
  assert_eq(missing_field.code(), "E_IMPORT_FAILED")
  let bad_id = @loomdb.import_events_jsonl(
    "{\"id\":\"b#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o\"}",
    "issue-42",
  ).unwrap_err()
  assert_eq(bad_id.code(), "E_INVALID_EVENT")
  // L128-132: rewrite task kind 归目标 task_id（跨 taskId import 场景）
  let line = "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o\"}"
  let duplicate = @loomdb.import_events_jsonl(line + "\n" + line, "issue-42").unwrap_err()
  assert_eq(duplicate.code(), "E_INVALID_EVENT")
  // import 现在会自动 rewrite task kind 事件归目标 task_id
  // 注意 id 必须是 author#clock 格式（valid_event 强约束）
  match
    @loomdb.import_events_jsonl(
      "{\"id\":\"a#2\",\"author\":\"a\",\"clock\":2,\"kind\":\"task\",\"taskId\":\"issue-42\",\"field\":\"status\",\"value\":\"blocked\"}",
      "issue-9",
    ) {
    Ok(merged) => assert_eq(merged.task_id(), "issue-9")
    Err(err) => assert_eq(err.code(), "should-not-fail")
  }
}

///|
test "import events validates identifiers" {
  let jsonl = "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o\"}"
  let empty_task = @loomdb.import_events_jsonl(jsonl, "").unwrap_err()
  assert_eq(empty_task.code(), "E_EMPTY_TASK_ID")
  let empty_agent = @loomdb.import_events_jsonl(jsonl, "issue-42", agent_id="").unwrap_err()
  assert_eq(empty_agent.code(), "E_EMPTY_AGENT_ID")
}

///|
test "store imports events and rejects duplicates" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.put_fact("repo:loombot", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let jsonl = box.export_events_jsonl()
  let store = @loomdb.new_store()
  let imported = expect(
    store.import_events_jsonl("issue-42", jsonl, agent_id="agent:copy"),
  )
  assert_eq(imported.state_hash(), box.state_hash())
  assert_eq(store.box_count(), 1)
  assert_eq(store.status("issue-42"), Some("active"))
  let duplicate = store.import_events_jsonl("issue-42", jsonl).unwrap_err()
  assert_eq(duplicate.code(), "E_BOX_EXISTS")
  let fresh = @loomdb.new_store()
  let inferred = expect(fresh.import_events(jsonl, agent_id="agent:copy"))
  assert_eq(inferred.task_id(), "issue-42")
}

///|
test "store import events infers task id" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let store = @loomdb.new_store()
  let imported = expect(store.import_events(box.export_events_jsonl()))
  assert_eq(imported.task_id(), "issue-42")
  assert_true(store.has_box("issue-42"))
}
