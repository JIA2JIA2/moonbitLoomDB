///|
test "events carry the writing agent identity" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:reviewer"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  assert_eq(event.author, "agent:reviewer")
  assert_eq(box.events()[0].author, "agent:reviewer")
  assert_true(event.id.has_prefix("agent:reviewer#"))
  assert_eq(box.timeline()[0].author, "agent:reviewer")
}

///|
test "box permissions gate writes and reads" {
  let owner = expect(@loomdb.create_box("issue-42", agent_id="agent:owner"))
  let _ = expect(owner.set_permission("agent:planner", "read"))
  let _ = expect(owner.set_permission("agent:reviewer", "write"))
  let _ = expect(owner.set_permission("agent:none", "none"))
  let text = owner.export_text()
  let planner = expect(@loomdb.import_box(text, "agent:planner"))
  let reviewer = expect(@loomdb.import_box(text, "agent:reviewer"))
  let blocked = expect(@loomdb.import_box(text, "agent:none"))
  assert_true(planner.can_read("agent:planner"))
  assert_false(planner.can_write("agent:planner"))
  assert_eq(
    planner.set_task("issue-42", "status", "blocked").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
  assert_eq(
    planner.set_permission("agent:planner", "write").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
  let _ = expect(planner.context("agent:planner", "issue-42"))
  let _ = expect(reviewer.set_task("issue-42", "status", "blocked"))
  assert_eq(
    blocked.context("agent:none", "issue-42").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
}

///|
test "field visibility hides owner from reviewer context" {
  let owner = expect(@loomdb.create_box("issue-42", agent_id="agent:owner"))
  let _ = expect(owner.set_task("issue-42", "owner", "agent:owner"))
  let _ = expect(owner.set_task("issue-42", "status", "blocked"))
  let _ = expect(owner.set_field_visibility("owner", "agent:reviewer", false))
  let text = owner.export_text()
  let reviewer = expect(@loomdb.import_box(text, "agent:reviewer"))
  let planner = expect(@loomdb.import_box(text, "agent:planner"))
  let reviewer_context = expect(reviewer.context("agent:reviewer", "issue-42"))
  assert_eq(reviewer_context.owner, None)
  let mut owner_field = false
  for field in reviewer_context.fields {
    if field.field == "owner" {
      owner_field = true
    }
  }
  assert_false(owner_field)
  let planner_context = expect(planner.context("agent:planner", "issue-42"))
  assert_eq(planner_context.owner, Some("agent:owner"))
}

///|
test "sensitive fields are redacted in context output" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:owner"))
  let _ = expect(box.set_task("issue-42", "token", "abc123"))
  let _ = expect(box.set_sensitive("token", true))
  let context = expect(box.context("agent:owner", "issue-42"))
  let mut token_value = ""
  for field in context.fields {
    if field.field == "token" {
      token_value = field.value
    }
  }
  assert_eq(token_value, "***")
  assert_false(context.render().contains("abc123"))
}

///|
test "integrity seal locates a tampered event" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:owner"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.seal_integrity())
  let clean = box.verify_integrity()
  assert_true(clean.ok)
  assert_eq(clean.checked, 4)
  let events = box.events()
  events[2] = {
    id: events[2].id,
    author: events[2].author,
    clock: events[2].clock,
    kind: TaskFieldSet("issue-42", "status", "tampered"),
    schema_version: events[2].schema_version,
  }
  let report = box.verify_events(events)
  assert_false(report.ok)
  assert_eq(report.tampered_position, 3)
  assert_true(report.expected_hash is Some(_))
  assert_true(report.actual_hash is Some(_))
}

///|
test "security settings survive export compaction and jsonl" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:owner"))
  let _ = expect(box.set_permission("agent:planner", "read"))
  let _ = expect(box.set_field_visibility("owner", "agent:reviewer", false))
  let _ = expect(box.set_sensitive("token", true))
  let _ = expect(box.set_task("issue-42", "octet", "abc123"))
  let _ = expect(box.seal_integrity())
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:owner"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(restored.permission("agent:planner"), "read")
  assert_true(restored.verify_events(restored.events()).ok)
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:owner",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(jsonl.permission("agent:planner"), "read")
  let _ = expect(box.compact())
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:owner"))
  assert_eq(compacted.state_hash(), before_hash)
  assert_eq(compacted.permission("agent:planner"), "read")
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:owner"),
  )
  assert_eq(packed.permission("agent:planner"), "read")
}

///|
test "store security wrappers cover settings" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:owner"))
  let _ = expect(store.set_permission("issue-42", "agent:planner", "read"))
  let _ = expect(
    store.set_field_visibility("issue-42", "owner", "agent:reviewer", false),
  )
  let _ = expect(store.set_sensitive("issue-42", "token", true))
  let _ = expect(box.set_task("issue-42", "token", "abc123"))
  let _ = expect(store.seal_integrity("issue-42"))
  assert_true(expect(store.verify_integrity("issue-42")).ok)
  assert_eq(
    store.set_permission("issue-404", "agent:x", "read").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store
    .set_field_visibility("issue-404", "owner", "agent:x", false)
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.set_sensitive("issue-404", "token", true).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.seal_integrity("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.verify_integrity("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
test "security settings validate access and fields" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:owner"))
  assert_eq(
    box.set_permission("agent:x", "admin").unwrap_err().code(),
    "E_INVALID_ACCESS",
  )
  assert_eq(
    box.set_permission(" ", "read").unwrap_err().code(),
    "E_EMPTY_AGENT_ID",
  )
  assert_eq(
    box.set_field_visibility(" ", "agent:x", false).unwrap_err().code(),
    "E_EMPTY_FIELD",
  )
  assert_eq(box.set_sensitive(" ", true).unwrap_err().code(), "E_EMPTY_FIELD")
}

///|
// G5：角色/组/继承——权限解析优先级：直接 > 组继承 > 角色默认 > 默认 write。
test "G5 role and group permission inheritance" {
  let b = expect(@loomdb.create_box("g5-perm", agent_id="agent:admin"))
  // 新 agent 默认 write（未授权时）。
  assert_eq(b.permission("agent:guest"), "write")
  // 赋角色 viewer → 默认 read。
  let _ = expect(b.set_role("agent:guest", "viewer"))
  assert_eq(b.permission("agent:guest"), "read")
  // admin 角色 → write。
  let _ = expect(b.set_role("agent:ops", "admin"))
  assert_eq(b.permission("agent:ops"), "write")
  // 组继承：组 "reviewers" 授权 read，agent:rev 加入组 → 权限 read。
  let _ = expect(b.set_group_permission("reviewers", "read"))
  let _ = expect(b.add_to_group("reviewers", "agent:rev"))
  assert_eq(b.permission("agent:rev"), "read")
  // 组升级为 write → 成员继承 write。
  let _ = expect(b.set_group_permission("reviewers", "write"))
  assert_eq(b.permission("agent:rev"), "write")
  // 直接权限覆盖组/角色（最高优先级）。
  let _ = expect(b.set_permission("agent:rev", "none"))
  assert_eq(b.permission("agent:rev"), "none")
}

///|
// G5：角色/组表是旁路归约态，不进 stateHash（与直接 permissions 不同）。
test "G5 role_group does not affect stateHash" {
  let b = expect(@loomdb.create_box("g5-ro", agent_id="agent:admin"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let before = b.state_hash()
  // 设角色/组（旁路）不应改变 stateHash。
  let _ = expect(b.set_role("agent:x", "viewer"))
  let _ = expect(b.add_to_group("g1", "agent:x"))
  let _ = expect(b.set_group_permission("g1", "read"))
  assert_eq(b.state_hash(), before)
}
