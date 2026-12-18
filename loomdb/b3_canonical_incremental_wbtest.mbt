// ──────────────────────────────────────────────────────────────
// B3 增量 canonical 验证：锚定行缓存（行内容由状态最后写事件的 event_id
// 唯一确定）。写路径零埋设——写后锚不匹配自动重生成，rebuild 重放后锚
// 匹配行复用。硬契约：任何写序列下 stateHash 与全量路径逐字节一致。
// ──────────────────────────────────────────────────────────────

///|
test "canonical line cache survives fact patch/new/retract with identical hash" {
  let a = unwrap_box(create_box("b3-canonical", agent_id="agent:planner"))
  unwrap_event(a.put_fact("s1", "p1", "v1"))
  unwrap_event(a.put_fact("s2", "p2", "v2"))
  // 首次构建（全 miss → 行缓存填充）
  let _ = a.state_hash()
  // 同 key 覆盖（FactState.event_id 锚变化 → 行重生成）
  unwrap_event(a.put_fact("s1", "p1", "v1-updated"))
  // 全量对照盒：与 a 完全相同的事件序列（含覆盖写——fact.event_id 进入
  // canonical 行，事件历史不同则 hash 本应不同）
  let full = unwrap_box(create_box("b3-canonical", agent_id="agent:planner"))
  unwrap_event(full.put_fact("s1", "p1", "v1"))
  unwrap_event(full.put_fact("s2", "p2", "v2"))
  unwrap_event(full.put_fact("s1", "p1", "v1-updated"))
  assert_eq(a.state_hash(), full.state_hash())
}

///|
test "canonical line cache survives rebuild reuse (invalidate keeps lines)" {
  let a = unwrap_box(create_box("b3-rebuild", agent_id="agent:planner"))
  for i in 1..<=5 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let hash_before = a.state_hash()
  assert_true(a.canonical_line_cache.length() > 0)
  // rebuild 全量重放：canonical_cache 失效但行缓存锚匹配 → 行复用
  a.rebuild()
  assert_eq(a.state_hash(), hash_before)
  // 命中率实证：rebuild 的快速路径内 state_hash() 已重建整串缓存——
  // 显式失效强制走 builder 行缓存路径
  a.canonical_cache = None
  profile_reset()
  profile_gate.val = true
  let _ = a.canonical()
  profile_gate.val = false
  assert_eq(stages_calls("canonical.line_hit"), 5)
  assert_eq(stages_calls("canonical.line_miss"), 0)
  profile_reset()
}

///|
test "field line cache anchored correctly across updates" {
  let a = unwrap_box(create_box("b3-field", agent_id="agent:planner"))
  unwrap_event(a.put_fact("s1", "p1", "v1"))
  unwrap_event(a.set_task("b3-field", "status", "open"))
  let _ = a.state_hash()
  // field 值更新（FieldState.event_id 锚变化 → 行重生成）
  unwrap_event(a.set_task("b3-field", "status", "blocked"))
  // 新 field 键（缓存 miss → 新行）
  unwrap_event(a.set_task("b3-field", "owner", "agent:planner"))
  // 全量对照盒：与 a 完全相同的事件序列（4 个事件，含中间态写——
  // FieldState.event_id 进入 canonical 行）
  let full = unwrap_box(create_box("b3-field", agent_id="agent:planner"))
  unwrap_event(full.put_fact("s1", "p1", "v1"))
  unwrap_event(full.set_task("b3-field", "status", "open"))
  unwrap_event(full.set_task("b3-field", "status", "blocked"))
  unwrap_event(full.set_task("b3-field", "owner", "agent:planner"))
  assert_eq(a.state_hash(), full.state_hash())
}

///|
test "line cache heals after partial invalidation (anchor self-heal)" {
  // 防御性验证：任何缓存丢失（模拟 copy 产物 / 缓存清空）——重建时
  // miss 重生成 + hit 混合 → hash 逐字节不变。
  let a = unwrap_box(create_box("b3-heal", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let expected = a.state_hash()
  // 全清（模拟 deep copy 产物）→ 重建全 miss → hash 不变
  let cache = a.canonical_line_cache
  let keys : Array[String] = []
  for k in cache.keys() {
    keys.push(k)
  }
  for k in keys {
    let _ = cache.remove(k)
  }
  // 写后失效语义 = incremental_update_caches 同款：hash 与 canonical 双缓存同清
  a.canonical_cache = None
  a.state_hash_cache = None
  assert_eq(a.state_hash(), expected)
  // 部分污染（写入一条过期锚的脏行）→ 整串缓存失效 → 重建时锚不匹配
  // 必 miss 重生成、其余 hit → hash 不变——锚自愈的核心场景：即使缓存
  // 被外部污染，行新鲜度仍由锚保证。
  let collected : Array[String] = []
  for k in cache.keys() {
    collected.push(k)
  }
  if collected.length() > 0 {
    cache.set(collected[0], ("stale-anchor", "|polluted|"))
  }
  a.canonical_cache = None
  a.state_hash_cache = None
  profile_reset()
  profile_gate.val = true
  let h = a.state_hash()
  profile_gate.val = false
  assert_eq(h, expected)
  assert_eq(stages_calls("canonical.line_miss"), 1)
  assert_eq(stages_calls("canonical.line_hit"), 2)
  profile_reset()
}
