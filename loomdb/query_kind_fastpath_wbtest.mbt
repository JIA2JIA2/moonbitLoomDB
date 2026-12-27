// ──────────────────────────────────────────────────────────────
// P2-10 kind-only 倒排直取（Box::query 的 kind_positions 快路径）等价锁死：
// 快路径（kind_positions 直取）与手工线性过滤（hits_all 全量遍历+同过滤
// 条件）结果逐元素一致——cursor/limit/kind 不存在三边界 + field-only/
// 无 kind 形态走线性分支的回归对照。
// ──────────────────────────────────────────────────────────────

///|
fn kt_unwrap_q(
  result : Result[Array[SearchHit], LoomError],
) -> Array[SearchHit] {
  match result {
    Ok(value) => value
    Err(err) => abort("query failed: \{err.code()}")
  }
}

///|
test "kind-only query: inverted fast path == linear filter (cursor/limit/miss)" {
  let box = match create_box("kt-query", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // 事件集：fact 3 条 + decision 2 条 + observation 2 条（text 含可检索词）
  for i in 0..<3 {
    let _ = box.put_fact("repo", "k\{i}", "value alpha \{i}")
  }
  let _ = box.add_decision("问题\{1}", "A", "理由 alpha")
  let _ = box.add_decision("问题\{2}", "B", "理由 beta")
  let _ = box.add_observation("lint", "pass", "观测 alpha")
  let _ = box.add_observation("lint", "fail", "观测 beta")
  let all = box.search_index()
  assert_eq(all.length(), 7)
  // 手工线性过滤参照（与改造前 else 分支逻辑同构）
  fn linear_filter(
    all : Array[SearchHit],
    kind : String?,
    cursor : Int32,
    limit : Int32?,
  ) -> Array[SearchHit] {
    let hits : Array[SearchHit] = []
    let mut taken = 0
    for hit in all {
      if hit.position <= cursor {
        continue
      }
      match kind {
        Some(k) => if hit.kind != k { continue }
        None => ()
      }
      hits.push(hit)
      taken = taken + 1
      match limit {
        Some(maximum) => if taken >= maximum { break }
        None => ()
      }
    }
    hits
  }
  // 形态 1：kind-only 无 limit/cursor（倒排直取全命中）
  let fast = kt_unwrap_q(
    box.query({
      kind: Some("decision"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  let expect = linear_filter(all, Some("decision"), -1, None)
  assert_eq(fast.length(), expect.length())
  assert_eq(fast.length(), 2)
  let mut same = true
  let mut i = 0
  while i < fast.length() {
    if fast[i].id != expect[i].id {
      same = false
      i = fast.length()
    }
    i += 1
  }
  assert_true(same)
  // 形态 2：kind-only + limit=1（倒排直取的截断边界）
  let limited = kt_unwrap_q(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: Some(1),
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  let expect_limited = linear_filter(all, Some("fact"), -1, Some(1))
  assert_eq(limited.length(), 1)
  assert_eq(limited[0].id, expect_limited[0].id)
  // 形态 3：kind-only + cursor（倒排直取的游标过滤）
  let mid = all[1].position // fact k2 的 position=2——cursor=2 过滤 position≤2，fact 剩 k3 一条
  let cursor_hits = kt_unwrap_q(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: Some("E" + mid.to_string()),
      range: None,
      bool_expr: None,
    }),
  )
  let expect_cursor = linear_filter(all, Some("fact"), mid, None)
  assert_eq(cursor_hits.length(), expect_cursor.length())
  assert_eq(cursor_hits.length(), 1)
  assert_eq(cursor_hits[0].id, all[2].id)
  assert_eq(cursor_hits[0].id, expect_cursor[0].id)
  // 形态 4：kind 不存在 → 空结果（倒排 miss 短路）
  let missing = kt_unwrap_q(
    box.query({
      kind: Some("nonexistent"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  assert_eq(missing.length(), 0)
  // 形态 5：field-only（field 有 value 无）走线性分支——回归对照
  // （参照=手工按 fields 含 "tool" 过滤——observation 独有字段）
  let field_only = kt_unwrap_q(
    box.query({
      kind: None,
      field: Some("tool"),
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  let expect_field : Array[SearchHit] = []
  for hit in all {
    match hit.fields.get("tool") {
      Some(_) => expect_field.push(hit)
      None => ()
    }
  }
  let mut field_same = true
  let mut j = 0
  while j < field_only.length() {
    if field_only[j].id != expect_field[j].id {
      field_same = false
      j = field_only.length()
    }
    j += 1
  }
  assert_eq(field_only.length(), 2)
  assert_true(field_same)
  // 形态 6：无 kind 无 field（全量列举语义）——线性分支回归对照
  let plain = kt_unwrap_q(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  assert_eq(plain.length(), 7)
}
