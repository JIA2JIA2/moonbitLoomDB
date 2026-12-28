// ──────────────────────────────────────────────────────────────
// C7 布尔组合下推跨盒查询锁死：
// ① query 带 bool_expr 与 eval_bool 结果逐元素等价（后过滤 kind/field/
//    value/range 在布尔命中集上 AND 生效）
// ② query_across 透传 bool_expr 到各盒，跨盒合并结果与各盒独立
//    eval_bool 后合并一致
// ③ limit/cursor 在 bool_expr 路径生效
// ④ bool_expr 为纯查询路径——不进 canonical/stateHash
// ──────────────────────────────────────────────────────────────

///|
fn c7_unwrap(result : Result[Array[SearchHit], LoomError]) -> Array[SearchHit] {
  match result {
    Ok(value) => value
    Err(err) => abort("c7 bool query failed: \{err.code()}")
  }
}

///|
fn c7_ids(hits : Array[SearchHit]) -> Array[String] {
  let ids : Array[String] = []
  for hit in hits {
    ids.push(hit.id)
  }
  ids
}

///|
test "c7: query bool_expr == eval_bool 等价 + 后过滤 + limit" {
  let box = match create_box("c7-single", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // 事件集：fact×2（alpha）+ decision（beta）+ observation（gamma, status=pass）
  let _ = box.put_fact("repo", "f1", "alpha one")
  let _ = box.put_fact("repo", "f2", "alpha two")
  let _ = box.add_decision("which way", "beta path", "pick beta")
  let _ = box.add_observation("lint", "pass", "gamma run")
  let all = box.search_index()
  let f1_id = all[0].id
  let f2_id = all[1].id
  let dec_id = all[2].id
  let obs_id = all[3].id

  // ① query(bool_expr=And(alpha, fact)) == eval_bool(And(alpha, fact))
  let and_expr = And([SearchText("alpha"), Kind("fact")])
  let via_eval = c7_unwrap(box.eval_bool(and_expr))
  let via_query = c7_unwrap(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: Some(and_expr),
    }),
  )
  assert_eq(c7_ids(via_eval), c7_ids(via_query))
  assert_eq(c7_ids(via_query), [f1_id, f2_id])

  // ② query(bool_expr) + kind 后过滤 AND：alpha∧fact ∧ kind=fact（幂等）
  let via_query_kind = c7_unwrap(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: Some(and_expr),
    }),
  )
  assert_eq(c7_ids(via_query_kind), [f1_id, f2_id])

  // ③ limit=1 在 bool_expr 路径生效（仅 f1）
  let via_limit = c7_unwrap(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: Some(1),
      cursor: None,
      range: None,
      bool_expr: Some(and_expr),
    }),
  )
  assert_eq(c7_ids(via_limit), [f1_id])

  // ④ OR 并集：alpha OR beta → [f1, f2, dec]
  let or_expr = Or([SearchText("alpha"), SearchText("beta")])
  let via_or = c7_unwrap(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: Some(or_expr),
    }),
  )
  assert_eq(c7_ids(via_or), [f1_id, f2_id, dec_id])

  // ⑤ NOT 补集：NOT alpha → [dec, obs]
  let not_expr = Not(SearchText("alpha"))
  let via_not = c7_unwrap(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: Some(not_expr),
    }),
  )
  assert_eq(c7_ids(via_not), [dec_id, obs_id])
}

///|
test "c7: query_across 下推 bool_expr 跨盒合并" {
  let store = new_store()
  match store.create_box("c7-box-a", agent_id="agent:a") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  match store.create_box("c7-box-b", agent_id="agent:b") {
    Ok(_) => ()
    Err(err) => abort("\{err.code()}")
  }
  // box-a: fact(alpha) + decision(beta)
  let _ = store.put_fact("c7-box-a", "repo", "a1", "alpha one")
  let _ = store.add_decision("c7-box-a", "qa", "beta a", "ra")
  // box-b: fact(alpha) + observation(gamma)
  let _ = store.put_fact("c7-box-b", "repo", "b1", "alpha two")
  let _ = store.add_observation("c7-box-b", "lint", "pass", "gamma run")

  // 布尔表达式：AND(alpha, fact) → 每盒独立 eval_bool
  let and_expr = And([SearchText("alpha"), Kind("fact")])
  let options : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: None,
    cursor: None,
    range: None,
    bool_expr: Some(and_expr),
  }
  let across = c7_unwrap(store.query_across(["c7-box-a", "c7-box-b"], options))
  // 每盒命中 1 条 fact(alpha)，合并 2 条，按 task/position/kind/id 排序
  assert_eq(across.length(), 2)
  // box-a 的 fact position=1, box-b 的 fact position=1 → 按 task_id 字典序 a<b
  assert_eq(across[0].task_id, "c7-box-a")
  assert_eq(across[1].task_id, "c7-box-b")
  assert_eq(across[0].kind, "fact")
  assert_eq(across[1].kind, "fact")

  // limit=1 全局截断：仅 box-a 的 fact
  let options_limit : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: Some(1),
    cursor: None,
    range: None,
    bool_expr: Some(and_expr),
  }
  let across_limit = c7_unwrap(
    store.query_across(["c7-box-a", "c7-box-b"], options_limit),
  )
  assert_eq(across_limit.length(), 1)
  assert_eq(across_limit[0].task_id, "c7-box-a")

  // 布尔表达式含 NOT：NOT alpha → box-a 的 decision + box-b 的 observation
  let not_expr = Not(SearchText("alpha"))
  let options_not : QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: None,
    cursor: None,
    range: None,
    bool_expr: Some(not_expr),
  }
  let across_not = c7_unwrap(
    store.query_across(["c7-box-a", "c7-box-b"], options_not),
  )
  // box-a: decision(beta)；box-b: observation(gamma) → 共 2 条
  assert_eq(across_not.length(), 2)
  let tasks : Array[String] = []
  for hit in across_not {
    tasks.push(hit.task_id)
  }
  assert_eq(tasks, ["c7-box-a", "c7-box-b"])
}

///|
test "c7: bool_expr 纯查询路径不影响 stateHash" {
  let box = match create_box("c7-hash", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let _ = box.put_fact("repo", "f1", "alpha one")
  let before = box.state_hash()
  // 多次 bool_expr 查询不应改变归约态
  let expr = And([SearchText("alpha"), Kind("fact")])
  let _ = c7_unwrap(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: Some(expr),
    }),
  )
  let _ = c7_unwrap(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: Some(Not(All)),
    }),
  )
  let after = box.state_hash()
  assert_eq(before, after)
}
