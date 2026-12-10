// ──────────────────────────────────────────────────────────────
// P2-12 布尔查询组合（SearchHit 集合代数）等价锁死：
// AND 交集（含空集短路/最小集驱动）/OR 并集/NOT 补集/嵌套括号/德摩根
// 恒等式/空组合恒等元——eval_bool 与手工集合运算逐元素一致。
// ──────────────────────────────────────────────────────────────

///|
fn bl_unwrap_q(
  result : Result[Array[SearchHit], LoomError],
) -> Array[SearchHit] {
  match result {
    Ok(value) => value
    Err(err) => abort("bool query failed: \{err.code()}")
  }
}

///|

///|
fn bl_same_ids(a : Array[SearchHit], b : Array[SearchHit]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  let mut i = 0
  while i < a.length() {
    if a[i].id != b[i].id {
      return false
    }
    i += 1
  }
  true
}

///|
fn bl_assert_ids(
  actual : Array[SearchHit],
  expected_ids : Array[String],
  label : String,
) -> Unit {
  if actual.length() != expected_ids.length() {
    abort(
      label +
      ": length mismatch actual=" +
      actual.length().to_string() +
      " expected=" +
      expected_ids.length().to_string(),
    )
  }
  let mut i = 0
  while i < actual.length() {
    if actual[i].id != expected_ids[i] {
      abort(
        label +
        ": position \{i} mismatch actual=" +
        actual[i].id +
        " expected=" +
        expected_ids[i],
      )
    }
    i += 1
  }
}

///|
test "bool query: leaves + AND/OR/NOT/嵌套/德摩根/恒等元" {
  let box = match create_box("bl-query", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // 事件集：fact×2（含 alpha）+ decision（含 beta）+ observation（含 gamma）
  let _ = box.put_fact("repo", "f1", "alpha one")
  let _ = box.put_fact("repo", "f2", "alpha two")
  let _ = box.add_decision("which way", "beta path", "pick beta")
  let _ = box.add_observation("lint", "pass", "gamma run")
  let all = box.search_index()
  assert_eq(all.length(), 4)
  // hits_all 序 = 事件序：f1(pos1) f2(pos2) decision(pos3) observation(pos4)
  let f1_id = all[0].id
  let f2_id = all[1].id
  let dec_id = all[2].id
  let obs_id = all[3].id

  // 叶子：SearchText（归一化子串）
  let alpha = bl_unwrap_q(box.eval_bool(SearchText("alpha")))
  bl_assert_ids(alpha, [f1_id, f2_id], "SearchText(alpha)")
  // 叶子：Kind
  let decisions = bl_unwrap_q(box.eval_bool(Kind("decision")))
  bl_assert_ids(decisions, [dec_id], "Kind(decision)")
  // 叶子：FieldEq（observation 的 status=pass）
  let passed = bl_unwrap_q(box.eval_bool(FieldEq("status", "pass")))
  bl_assert_ids(passed, [obs_id], "FieldEq(status,pass)")
  // All = 全集
  bl_assert_ids(
    bl_unwrap_q(box.eval_bool(All)),
    [f1_id, f2_id, dec_id, obs_id],
    "All",
  )

  // AND：SearchText(alpha) AND Kind(fact) → 2 条
  let and1 = bl_unwrap_q(
    box.eval_bool(And([SearchText("alpha"), Kind("fact")])),
  )
  bl_assert_ids(and1, [f1_id, f2_id], "AND alpha∧fact")
  // AND 空集短路：alpha AND decision → 空（alpha 不在 decision）
  let and_empty = bl_unwrap_q(
    box.eval_bool(And([SearchText("alpha"), Kind("decision")])),
  )
  assert_eq(and_empty.length(), 0)
  // OR：alpha OR beta → 3 条
  let or1 = bl_unwrap_q(
    box.eval_bool(Or([SearchText("alpha"), SearchText("beta")])),
  )
  bl_assert_ids(or1, [f1_id, f2_id, dec_id], "OR alpha∨beta")
  // NOT：NOT alpha → 全集补集（decision+observation）
  let not_alpha = bl_unwrap_q(box.eval_bool(Not(SearchText("alpha"))))
  bl_assert_ids(not_alpha, [dec_id, obs_id], "NOT alpha")
  // NOT All = 空集
  let not_all = bl_unwrap_q(box.eval_bool(Not(All)))
  assert_eq(not_all.length(), 0)

  // 嵌套括号：(alpha OR beta) AND NOT observation → f1/f2/decision
  let nested = bl_unwrap_q(
    box.eval_bool(
      And([
        Or([SearchText("alpha"), SearchText("beta")]),
        Not(Kind("observation")),
      ]),
    ),
  )
  bl_assert_ids(nested, [f1_id, f2_id, dec_id], "嵌套 (alpha∨beta)∧¬obs")

  // 德摩根：NOT(A AND B) == NOT A OR NOT B（A=alpha, B=decision）
  let demorgan_left = bl_unwrap_q(
    box.eval_bool(Not(And([SearchText("alpha"), Kind("decision")]))),
  )
  let demorgan_right = bl_unwrap_q(
    box.eval_bool(Or([Not(SearchText("alpha")), Not(Kind("decision"))])),
  )
  assert_true(bl_same_ids(demorgan_left, demorgan_right))
  // A∧B=空集（alpha 与 decision 交集空）→ NOT(∅)=全集 4 条——德摩根数学
  assert_eq(demorgan_left.length(), 4)

  // 恒等元：And([]) = 全集；Or([]) = 空集
  bl_assert_ids(
    bl_unwrap_q(box.eval_bool(And([]))),
    [f1_id, f2_id, dec_id, obs_id],
    "And([])=全集",
  )
  assert_eq(bl_unwrap_q(box.eval_bool(Or([]))).length(), 0)
  // 空集短路传播：AND([alpha, AND([])]) → AND([]) 全集不影响——实际含空子？
  // AND([]) 求值为全集 → 非空短路不触发 → 结果=alpha 集合
  let and_identity = bl_unwrap_q(
    box.eval_bool(And([SearchText("alpha"), And([])])),
  )
  bl_assert_ids(and_identity, [f1_id, f2_id], "AND alpha∧全集=alpha")
}
