// ── C3 范围/比较算子测试：op 语义、维度提取、三路径等价、确定性排序 ──

///|
/// C3 数值比较：object 为整数字符串 → 整数序（"12" > "5"，字典序会错判）。
/// 纯 range（无 kind/field）走线性路径。
test "range operators with integer comparison on linear path" {
  let box = expect(@loomdb.create_box("c3-int", agent_id="agent:src"))
  let _ = expect(box.put_fact("item", "c5", "5"))
  let _ = expect(box.put_fact("item", "c12", "12"))
  let _ = expect(box.put_fact("item", "c3", "3"))
  let eq_clauses : Array[@loomdb.RangeClause] = [
    { field: "object", op: "==", value: "12", },
  ]
  let ge_clauses : Array[@loomdb.RangeClause] = [
    { field: "object", op: ">=", value: "5", },
  ]
  let lt_clauses : Array[@loomdb.RangeClause] = [
    { field: "object", op: "<", value: "5", },
  ]
  // ==：精确数值等值
  let eq = expect(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(eq_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(eq.length(), 1)
  assert_eq(eq[0].fields.get("object"), Some("12"))
  // >=：数值序（字典序会把 "12" 排在 "3" 前——数值比较 "12">="5" 成立）
  let ge = expect(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(ge_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(ge.length(), 2)
  // <：数值序（仅 3 < 5）
  let lt = expect(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(lt_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(lt.length(), 1)
  assert_eq(lt[0].fields.get("object"), Some("3"))
}

///|
/// C3 clock 维度：解析自 event_id（author#clock）——写序 = clock 序。
test "clock dimension filters by event clock" {
  let box = expect(@loomdb.create_box("c3-clock", agent_id="agent:src"))
  for i in 1..<=5 {
    // subject 互异：同 subject#predicate 是 LWW 覆盖语义（单条 fact），
    // clock 维度需要多条独立 fact（clock 1..5）
    let _ = expect(box.put_fact("s\{i}", "p", "v\{i}"))
  }
  let early_clauses : Array[@loomdb.RangeClause] = [
    { field: "clock", op: "<=", value: "3", },
  ]
  let late_clauses : Array[@loomdb.RangeClause] = [
    { field: "clock", op: ">=", value: "4", },
  ]
  // clock <= 3：前 3 条（s1..s5 不同 fact，clock 1..5）
  let early = expect(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(early_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(early.length(), 3)
  // clock >= 4：后 2 条
  let late = expect(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(late_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(late.length(), 2)
}

///|
/// C3 confidence 维度（浮点比较）：put_fact confidence 参数 → 浮点序；
/// 维度缺失不匹配（无 confidence 的事实配 confidence 子句 → 不命中）。
test "confidence dimension uses double comparison" {
  let box = expect(@loomdb.create_box("c3-conf", agent_id="agent:src"))
  let _ = expect(box.put_fact("repo", "high", "a", confidence=0.9))
  let _ = expect(box.put_fact("repo", "mid", "b", confidence=0.5))
  let _ = expect(box.put_fact("repo", "low", "c", confidence=0.1))
  let clauses : Array[@loomdb.RangeClause] = [
    { field: "confidence", op: ">=", value: "0.5", },
  ]
  let hits = expect(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(clauses),
      bool_expr: None,
    }),
  )
  assert_eq(hits.length(), 2)
  let _ = expect(box.put_fact("repo", "bare", "d"))
  let bare = expect(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(clauses),
      bool_expr: None,
    }),
  )
  assert_eq(bare.length(), 2)
}

///|
/// C3 valid_from 维度（字典序日期比较）+ 多子句 AND 语义。
test "valid_from dimension and multi-clause AND semantics" {
  let box = expect(@loomdb.create_box("c3-vf", agent_id="agent:src"))
  let _ = expect(box.put_fact("repo", "old", "a", valid_from="2026-01-01"))
  let _ = expect(box.put_fact("repo", "new", "b", valid_from="2027-06-01"))
  let clauses : Array[@loomdb.RangeClause] = [
    { field: "valid_from", op: ">=", value: "2026-06-01", },
    { field: "valid_from", op: "<=", value: "2027-12-31", },
  ]
  let hits = expect(
    box.query({
      kind: Some("fact"),
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(clauses),
      bool_expr: None,
    }),
  )
  assert_eq(hits.length(), 1)
  assert_eq(hits[0].id, "repo#new")
}

///|
/// C3 三路径等价：field+value 等值走 field 倒排直取、纯 range 走线性——
/// range 与各路径组合的结果一致，且输出顺序 = 无 range 全量序列的子集序
/// （确定性排序不变验收）。
test "range composes with all three query paths order-preserving" {
  let box = expect(@loomdb.create_box("c3-paths", agent_id="agent:src"))
  let _ = expect(box.put_fact("repo", "buildTool", "5"))
  let _ = expect(box.put_fact("repo", "testCmd", "12"))
  let _ = expect(box.put_fact("repo", "lintCmd", "3"))
  let _ = expect(box.put_fact("repo", "other", "20"))
  let field_clauses : Array[@loomdb.RangeClause] = [
    { field: "object", op: ">=", value: "5", },
  ]
  let linear_clauses : Array[@loomdb.RangeClause] = [
    { field: "object", op: ">=", value: "5", },
  ]
  // 路径 A：field 倒排直取（field+value 齐全）+ range
  let via_field = expect(
    box.query({
      kind: Some("fact"),
      field: Some("predicate"),
      value: Some("buildTool"),
      limit: None,
      cursor: None,
      range: Some(field_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(via_field.length(), 1)
  assert_eq(via_field[0].id, "repo#buildTool")
  // 路径 B：线性（纯 range）——全量中 object>=5 的 3 条，顺序 = 全量序
  let linear = expect(
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(linear_clauses),
      bool_expr: None,
    }),
  )
  assert_eq(linear.length(), 3)
  // 确定性排序不变：linear 是无 range 全量的保持序子集
  let all = expect(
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
  let mut cursor_all = 0
  for hit in linear {
    let mut found = false
    while cursor_all < all.length() {
      if all[cursor_all].id == hit.id {
        found = true
        cursor_all = cursor_all + 1
        break
      }
      cursor_all = cursor_all + 1
    }
    assert_true(found)
  }
}

///|
/// C3 非法 op → InvalidQuery（错误输入可判别，对齐 C4 布尔查询验收风格）。
test "invalid range operator returns InvalidQuery" {
  let box = expect(@loomdb.create_box("c3-bad", agent_id="agent:src"))
  let _ = expect(box.put_fact("s", "p", "v"))
  let clauses : Array[@loomdb.RangeClause] = [
    { field: "object", op: "!=", value: "v", },
  ]
  match
    box.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: Some(clauses),
      bool_expr: None,
    }) {
    Ok(_) => abort("expected InvalidQuery on bad range operator")
    Err(error) => assert_eq(error.code(), "E_INVALID_QUERY")
  }
}
