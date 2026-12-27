// ──────────────────────────────────────────────────────────────
// I6：上下文预算智能裁剪——按重要性（confidence）/新鲜度（clock）
// 选择删除项，而非原 LIFO pop。
// ──────────────────────────────────────────────────────────────

///|
// I6：裁剪 facts 时保留高 confidence，删低 confidence。
test "i6: fact trim keeps high confidence drops low confidence" {
  let b = expect(@loomdb.create_box("i6-fact-conf", agent_id="agent:a"))
  // fact1 高 confidence，fact2 低 confidence
  let _ = expect(b.put_fact("s1", "p", "v1", confidence=0.9))
  let _ = expect(b.put_fact("s2", "p", "v2", confidence=0.1))
  // 预算 max_items=1：只保留 1 个 item——应保留高 confidence 的 fact1。
  let pack = expect(
    b.context("agent:a", "i6-fact-conf", budget={
      max_items: Some(1),
      max_chars: None,
    }),
  )
  assert_eq(pack.facts.length(), 1)
  assert_eq(pack.facts[0].subject, "s1")
}

///|
// I6：无 confidence 的 fact（None=0.0）被优先删除。
test "i6: fact trim drops no-confidence fact first" {
  let b = expect(@loomdb.create_box("i6-fact-noconf", agent_id="agent:a"))
  // fact_a 无 confidence，fact_b 有 0.5 confidence
  let _ = expect(b.put_fact("s_a", "p", "v_a"))
  let _ = expect(b.put_fact("s_b", "p", "v_b", confidence=0.5))
  let pack = expect(
    b.context("agent:a", "i6-fact-noconf", budget={
      max_items: Some(1),
      max_chars: None,
    }),
  )
  assert_eq(pack.facts.length(), 1)
  assert_eq(pack.facts[0].subject, "s_b")
}

///|
// I6：observations 裁剪优先保留 failed（诊断价值），再按 clock 删最旧。
// 用 view="reviewer" 排除 fields/facts/decisions 等干扰。default status=blocked
// 会产生 1 个 blocked_reason（item_count = 2 obs + 1 blocked_reason = 3）。
// budget=2：裁 1 个 obs（passed），留 failed obs2 + blocked_reason。
test "i6: observation trim keeps failed drops oldest non-failed" {
  let b = expect(@loomdb.create_box("i6-obs", agent_id="agent:a"))
  // obs1: passed（非 failed）
  let _ = expect(b.add_observation("tool1", "passed", "r1"))
  // obs2: failed（诊断价值——应保留）
  let _ = expect(b.add_observation("tool2", "fail", "r2"))
  // budget=2：裁 1 个 obs（passed），留 failed obs2 + blocked_reason。
  let pack = expect(
    b.context("agent:a", "i6-obs", view="reviewer", budget={
      max_items: Some(2),
      max_chars: None,
    }),
  )
  assert_eq(pack.observations.length(), 1)
  assert_eq(pack.observations[0].status, "fail")
}

///|
// I6：全是 failed observations 时，裁最旧（clock 最低）那个。
// item_count = 2 obs + 2 blocked_reasons（每个 failed obs 一个 reason）= 4。
// budget=3：裁 1 个最旧 failed obs（old, clock=1），留 new（clock=2）。
test "i6: observation trim all failed drops oldest" {
  let b = expect(@loomdb.create_box("i6-obs-allfail", agent_id="agent:a"))
  // 两个 failed observations
  let _ = expect(b.add_observation("tool_old", "fail", "old"))
  let _ = expect(b.add_observation("tool_new", "fail", "new"))
  // budget=3：裁 1 个最旧 failed obs（old），留 new。
  let pack = expect(
    b.context("agent:a", "i6-obs-allfail", view="reviewer", budget={
      max_items: Some(3),
      max_chars: None,
    }),
  )
  assert_eq(pack.observations.length(), 1)
  assert_eq(pack.observations[0].summary, "new")
}

///|
// I6：stateHash 不受裁剪影响（trim 是 context 渲染层派生，不改归约态）。
test "i6: trim does not change state_hash" {
  let b = expect(@loomdb.create_box("i6-statehash", agent_id="agent:a"))
  let _ = expect(b.put_fact("s1", "p", "v1", confidence=0.9))
  let _ = expect(b.put_fact("s2", "p", "v2", confidence=0.1))
  let before = b.state_hash()
  // 触发一次裁剪
  let _ = expect(
    b.context("agent:a", "i6-statehash", budget={
      max_items: Some(1),
      max_chars: None,
    }),
  )
  let after = b.state_hash()
  assert_eq(before, after)
}

///|
// I6：预算可满足时，高 confidence fact 全部保留（不被过度裁剪）。
test "i6: sufficient budget keeps all facts" {
  let b = expect(@loomdb.create_box("i6-full", agent_id="agent:a"))
  let _ = expect(b.put_fact("s1", "p", "v1", confidence=0.9))
  let _ = expect(b.put_fact("s2", "p", "v2", confidence=0.1))
  // 预算足够大 → 不裁剪
  let pack = expect(
    b.context("agent:a", "i6-full", budget={
      max_items: Some(100),
      max_chars: None,
    }),
  )
  assert_eq(pack.facts.length(), 2)
}
