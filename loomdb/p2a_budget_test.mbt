///|
// P2-a：context 预算 max_chars 不可满足时应返回 InvalidBudget，而非静默超预算。
test "context budget returns InvalidBudget when unsatisfiable" {
  let b = expect(@loomdb.create_box("p2a-floor", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v"))
  match
    b.context("agent:a", "p2a-floor", budget={
      max_items: None,
      max_chars: Some(1),
    }) {
    Ok(_) => abort("expected E_INVALID_BUDGET")
    Err(error) => assert_eq(error.code(), "E_INVALID_BUDGET")
  }
}

///|
// P2-a：裁剪时保护 current_decision，不得把当前决策从 decisions 列表中裁掉。
test "context trim keeps current decision" {
  let b = expect(@loomdb.create_box("p2a-keep", agent_id="agent:a"))
  let _ = expect(b.add_decision("q", "c", "r"))
  let _ = expect(b.put_fact("s", "p", "v"))
  let pack = expect(
    b.context("agent:a", "p2a-keep", budget={
      max_items: Some(1),
      max_chars: None,
    }),
  )
  assert_true(pack.current_decision is Some(_))
  let mut has_current = false
  for decision in pack.decisions {
    if decision.id == "decision:d1" {
      has_current = true
    }
  }
  assert_true(has_current)
  assert_eq(pack.facts.length(), 0)
}
