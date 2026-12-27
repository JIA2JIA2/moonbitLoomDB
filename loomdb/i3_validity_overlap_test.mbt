// ──────────────────────────────────────────────────────────────
// I3 事实有效期冲突检测（轨道 I 语义扩展）：FactSet 携带 valid_from/valid_to
// 时，归约期不自动报冲突（保持 stateHash 不变），但提供只读查询
// find_overlapping_facts 返回时间窗口重叠的事实集合。
// ──────────────────────────────────────────────────────────────

///|
// I3：两个时间窗口重叠时，find_overlapping_facts 返回该事实。
test "I3 find_overlapping_facts detects overlapping windows" {
  let box = expect(@loomdb.create_box("i3-overlap", agent_id="agent:writer"))
  // 写入一个带有效期的事实：[2026-01-01, 2026-01-31]
  let _ = expect(
    box.put_fact(
      "repo",
      "status",
      "active",
      valid_from="2026-01-01",
      valid_to="2026-01-31",
    ),
  )

  // 用一个重叠窗口查询：[2026-01-15, 2026-02-15]——应命中。
  let overlaps = box.find_overlapping_facts(
    Some("2026-01-15"),
    Some("2026-02-15"),
  )
  assert_eq(overlaps.length(), 1)
  assert_eq(overlaps[0].object, "active")
}

///|
// I3：不重叠的窗口不命中。
test "I3 find_overlapping_facts excludes non-overlapping" {
  let box = expect(@loomdb.create_box("i3-nonoverlap", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact(
      "repo",
      "status",
      "active",
      valid_from="2026-01-01",
      valid_to="2026-01-31",
    ),
  )

  // 窗口 [2026-02-01, 2026-02-28] 不重叠——不命中。
  let overlaps = box.find_overlapping_facts(
    Some("2026-02-01"),
    Some("2026-02-28"),
  )
  assert_eq(overlaps.length(), 0)
}

///|
// I3：无有效期的事实不参与重叠判定。
test "I3 facts without validity are excluded from overlap" {
  let box = expect(@loomdb.create_box("i3-noperiod", agent_id="agent:writer"))
  // 无有效期的事实。
  let _ = expect(box.put_fact("repo", "status", "active"))
  // 带有效期的事实。
  let _ = expect(
    box.put_fact(
      "repo",
      "owner",
      "alice",
      valid_from="2026-01-01",
      valid_to="2026-01-31",
    ),
  )

  // 查询窗口 [2026-01-15, 2026-02-15]——只应命中 owner，不命中无有效期的 status。
  let overlaps = box.find_overlapping_facts(
    Some("2026-01-15"),
    Some("2026-02-15"),
  )
  assert_eq(overlaps.length(), 1)
  assert_eq(overlaps[0].predicate, "owner")
}

///|
// I3：find_overlapping_facts 是只读查询，不改 stateHash。
test "I3 find_overlapping_facts is read-only" {
  let box = expect(@loomdb.create_box("i3-readonly", agent_id="agent:writer"))
  let _ = expect(
    box.put_fact(
      "repo",
      "status",
      "active",
      valid_from="2026-01-01",
      valid_to="2026-01-31",
    ),
  )
  let before = box.state_hash()
  // 多次查询不改 stateHash。
  let _ = box.find_overlapping_facts(Some("2026-01-15"), Some("2026-02-15"))
  let _ = box.find_overlapping_facts(Some("2026-01-15"), Some("2026-02-15"))
  assert_eq(box.state_hash(), before)
}
