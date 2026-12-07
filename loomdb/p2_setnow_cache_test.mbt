///|
// P2-1：set_now 改变时间后，搜索索引缓存必须失效（事实时效过滤按 now）。
test "set_now invalidates search index cache" {
  let b = expect(@loomdb.create_box("p2-now", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "uniquevalue", valid_to="2026-01-01"))
  // 默认 now=9999 → 该事实已过期，搜索不应命中。
  let n0 = expect(b.search("uniquevalue")).length()
  let _ = expect(b.set_now("2025-06-01"))
  // 回到有效期内 → 应命中（旧缓存若不失效会仍为 0）。
  let n1 = expect(b.search("uniquevalue")).length()
  assert_eq(n0, 0)
  assert_eq(n1, 1)
}
