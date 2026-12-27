///|
test "set policy gates next actions on blocked tasks" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(box.set_policy("next", "only_blocked", true))
  let kind = match event.kind {
    PolicySet(scope, key, value, enabled) => {
      assert_eq(scope, "box")
      assert_eq(key, "next")
      assert_eq(value, "only_blocked")
      assert_true(enabled)
      "policy"
    }
    _ => abort("expected policy event")
  }
  assert_eq(kind, "policy")
  let policies = box.list_policies()
  assert_eq(policies.length(), 1)
  assert_eq(policies[0].scope, "box")
  assert_eq(policies[0].value, "only_blocked")
  assert_true(policies[0].enabled)
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 0)
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 1)
}

///|
test "disable policy restores the previous next behavior" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let _ = expect(box.disable_policy("next", "only_blocked"))
  let policies = box.list_policies()
  assert_eq(policies.length(), 1)
  assert_false(policies[0].enabled)
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 1)
}

///|
test "policy scope isolates tasks" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.set_policy("next", "only_blocked", true, scope="task:issue-99"),
  )
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 1)
  let _ = expect(
    box.set_policy("next", "only_blocked", true, scope="task:issue-42"),
  )
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 0)
  let policies = box.list_policies()
  assert_eq(policies.length(), 2)
  let mut task_scope_seen = false
  let mut other_scope_seen = false
  for policy in policies {
    if policy.scope == "task:issue-42" {
      task_scope_seen = true
    }
    if policy.scope == "task:issue-99" {
      other_scope_seen = true
    }
  }
  assert_true(task_scope_seen)
  assert_true(other_scope_seen)
}

///|
test "new policy overwrites the same scope and key" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let _ = expect(box.put_fact("repo", "noise", "value"))
  let _ = expect(box.set_policy("next", "run_all", true))
  assert_eq(box.event_count(), 3)
  let policies = box.list_policies()
  assert_eq(policies.length(), 1)
  assert_eq(policies[0].value, "run_all")
  assert_true(policies[0].enabled)
  assert_eq(expect(box.next("agent:planner", "issue-42")).length(), 1)
  let _ = expect(box.disable_policy("next", "run_all"))
  assert_false(box.list_policies()[0].enabled)
}

///|
test "policy overwrite follows lamport ordering across merge" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.set_policy("next", "only_blocked", true))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo", "noise", "value"))
  let _ = expect(b.set_policy("next", "run_all", true))
  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  for merged in [forward, backward] {
    let policies = merged.list_policies()
    assert_eq(policies.length(), 1)
    assert_eq(policies[0].value, "run_all")
    assert_eq(expect(merged.next("agent:planner", "issue-42")).length(), 1)
  }
}

///|
test "set policy validates scope key and value" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.set_policy("next", "only_blocked", true, scope=" ").unwrap_err().code(),
    "E_EMPTY_POLICY_SCOPE",
  )
  assert_eq(
    box.set_policy("", "only_blocked", true).unwrap_err().code(),
    "E_EMPTY_POLICY_KEY",
  )
  assert_eq(
    box.set_policy("next", "", true).unwrap_err().code(),
    "E_EMPTY_POLICY_VALUE",
  )
  assert_eq(box.event_count(), 0)
}

///|
test "policies survive export compaction jsonl and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_policy("next", "only_blocked", true))
  let _ = expect(box.put_fact("repo", "noise", "value"))
  let _ = expect(box.set_policy("next", "run_all", true))
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let restored_policies = restored.list_policies()
  assert_eq(restored_policies.length(), 1)
  assert_eq(restored_policies[0].value, "run_all")
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(jsonl.list_policies()[0].value, "run_all")
  let _ = expect(box.compact())
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(compacted.state_hash(), before_hash)
  assert_eq(compacted.list_policies()[0].value, "run_all")
  assert_eq(expect(compacted.next("agent:copy", "issue-42")).length(), 1)
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.list_policies()[0].value, "run_all")
}

///|
test "forked boxes rewrite task policy scope" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(
    box.set_policy("next", "only_blocked", true, scope="task:issue-42"),
  )
  let _ = expect(box.compact())
  let forked = expect(box.fork("issue-43"))
  let policies = forked.list_policies()
  assert_eq(policies.length(), 1)
  assert_eq(policies[0].scope, "task:issue-43")
  assert_eq(expect(forked.next("agent:planner", "issue-43")).length(), 0)
}

///|
test "store policy writes cover listing and missing boxes" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    store.set_policy(
      "issue-42",
      "next",
      "only_blocked",
      true,
      scope="task:issue-42",
    ),
  )
  let scope = match event.kind {
    PolicySet(scope, _, _, _) => scope
    _ => abort("expected policy event")
  }
  assert_eq(scope, "task:issue-42")
  assert_eq(expect(store.policies("issue-42")).length(), 1)
  let _ = expect(
    store.disable_policy(
      "issue-42",
      "next",
      "only_blocked",
      scope="task:issue-42",
    ),
  )
  assert_false(expect(store.policies("issue-42"))[0].enabled)
  assert_eq(
    store
    .set_policy("issue-404", "next", "only_blocked", true)
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(store.policies("issue-404").unwrap_err().code(), "E_TASK_NOT_FOUND")
  assert_eq(
    store
    .disable_policy("issue-404", "next", "only_blocked")
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
// I9：TTL 自动归档——设 retention=N 后 apply_retention 把最早事件 compact 进
// base，仅保留最近 N 个热事件；stateHash 不变（compact hash 不变契约）。
test "I9 apply_retention archives oldest events" {
  let b = expect(@loomdb.create_box("i9-ttl", agent_id="agent:a"))
  let _ = expect(b.put_fact("s1", "p", "v1"))
  let _ = expect(b.put_fact("s2", "p", "v2"))
  let _ = expect(b.put_fact("s3", "p", "v3"))
  let _ = expect(b.put_fact("s4", "p", "v4"))
  // 保留最近 2 个事件。
  let _ = expect(b.set_policy("retention", "2", true))
  let before = b.state_hash()
  let report = expect(b.apply_retention())
  // 5 事件（4 fact + 1 policy），保留最近 2 个 → 归档最早 3 个，kept=2。
  match report {
    Some(rep) => {
      assert_eq(rep.removed, 3)
      assert_eq(rep.kept, 2)
    }
    None => assert_true(false)
  }
  // stateHash 逐字节不变（compact hash 不变契约）。
  assert_eq(b.state_hash(), before)
}

///|
// I9：未设 retention / ttl >= 事件数 → apply_retention 返回 None 不动作。
test "I9 apply_retention no-op when below threshold" {
  let b = expect(@loomdb.create_box("i9-noop", agent_id="agent:a"))
  let _ = expect(b.put_fact("s1", "p", "v1"))
  let _ = expect(b.put_fact("s2", "p", "v2"))
  // 未设 retention → None。
  match expect(b.apply_retention()) {
    Some(_) => assert_true(false)
    None => ()
  }
  // 设 retention=5（>= 2 事件）→ None（没有可归档的前缀）。
  let _ = expect(b.set_policy("retention", "5", true))
  match expect(b.apply_retention()) {
    Some(_) => assert_true(false)
    None => ()
  }
  // 非法 value（非数字）→ None。
  let _ = expect(b.set_policy("retention", "abc", true))
  match expect(b.apply_retention()) {
    Some(_) => assert_true(false)
    None => ()
  }
}

///|
// I9：disabled retention policy 不触发归档。
test "I9 disabled retention does not archive" {
  let b = expect(@loomdb.create_box("i9-disabled", agent_id="agent:a"))
  let _ = expect(b.put_fact("s1", "p", "v1"))
  let _ = expect(b.put_fact("s2", "p", "v2"))
  let _ = expect(b.put_fact("s3", "p", "v3"))
  let _ = expect(b.set_policy("retention", "1", true))
  let _ = expect(b.disable_policy("retention", "1"))
  match expect(b.apply_retention()) {
    Some(_) => assert_true(false)
    None => ()
  }
}
