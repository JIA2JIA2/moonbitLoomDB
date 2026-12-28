// ──────────────────────────────────────────────────────────────
// I8 跨盒联邦查询锁死：
// ① 自动发现所有 active 盒，无需显式传 task_ids
// ② 按 agent 读权限过滤（can_read != "none"）
// ③ archived 盒不参与
// ④ 权限过滤后无可见盒 → 空结果
// ⑤ 与显式 query_across（传全部可见盒）结果一致
// ──────────────────────────────────────────────────────────────

///|
fn i8_unwrap(result : Result[Array[SearchHit], LoomError]) -> Array[SearchHit] {
  match result {
    Ok(value) => value
    Err(err) => abort("i8 federated failed: \{err.code()}")
  }
}

///|
test "i8: 自动发现 active 盒 + 权限过滤 + 与显式 across 一致" {
  let store = new_store()
  // 三个 active 盒
  match store.create_box("i8-a", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  match store.create_box("i8-b", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  match store.create_box("i8-c", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  // 每个盒写一条 fact(alpha)
  let _ = store.put_fact("i8-a", "repo", "a1", "alpha one")
  let _ = store.put_fact("i8-b", "repo", "b1", "alpha two")
  let _ = store.put_fact("i8-c", "repo", "c1", "alpha three")

  let options : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: None,
    cursor: None,
    range: None,
    bool_expr: None,
  }

  // ① 联邦查询：owner agent 可读全部 3 盒 → 3 条
  let federated = i8_unwrap(
    store.query_across_federated("agent:owner", options),
  )
  assert_eq(federated.length(), 3)
  let tasks : Array[String] = []
  for hit in federated {
    tasks.push(hit.task_id)
  }
  assert_eq(tasks, ["i8-a", "i8-b", "i8-c"])

  // ② 与显式 query_across 结果一致
  let explicit = i8_unwrap(
    store.query_across(["i8-a", "i8-b", "i8-c"], options),
  )
  assert_eq(federated.length(), explicit.length())
}

///|
test "i8: archived 盒不参与 + 权限过滤" {
  let store = new_store()
  match store.create_box("i8-active", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  match store.create_box("i8-secret", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  // 归档一个盒
  match store.archive_box("i8-active") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  // secret 盒对 agent:other 设为 none
  let secret_box = match store.box("i8-secret") {
    Some(b) => b
    None => abort("secret box not found")
  }
  let _ = secret_box.set_permission("agent:other", "none")
  let _ = store.put_fact("i8-secret", "repo", "s1", "secret fact")

  let options : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: None,
    cursor: None,
    range: None,
    bool_expr: None,
  }

  // ① agent:owner：active 已归档（排除），secret 可读 → 1 条
  let owner_sees = i8_unwrap(
    store.query_across_federated("agent:owner", options),
  )
  assert_eq(owner_sees.length(), 1)
  assert_eq(owner_sees[0].task_id, "i8-secret")

  // ② agent:other：secret 被拒（none），active 已归档 → 空
  let other_sees = i8_unwrap(
    store.query_across_federated("agent:other", options),
  )
  assert_eq(other_sees.length(), 0)
}

///|
test "i8: 无可见盒时空结果" {
  let store = new_store()
  match store.create_box("i8-empty", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  // 归档后无 active 盒
  let _ = store.archive_box("i8-empty")

  let options : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: None,
    cursor: None,
    range: None,
    bool_expr: None,
  }
  let result = i8_unwrap(store.query_across_federated("agent:owner", options))
  assert_eq(result.length(), 0)
}

///|
test "i8: 联邦查询复用下推（limit 生效）" {
  let store = new_store()
  match store.create_box("i8-limit-a", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  match store.create_box("i8-limit-b", agent_id="agent:owner") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  let _ = store.put_fact("i8-limit-a", "repo", "a1", "alpha one")
  let _ = store.put_fact("i8-limit-b", "repo", "b1", "alpha two")

  let options : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: Some(1),
    cursor: None,
    range: None,
    bool_expr: None,
  }
  let limited = i8_unwrap(store.query_across_federated("agent:owner", options))
  assert_eq(limited.length(), 1)
  assert_eq(limited[0].task_id, "i8-limit-a")
}
