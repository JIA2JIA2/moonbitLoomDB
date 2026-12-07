///|
// 缓存优化回归：引用索引缓存必须在状态变更后失效，不能返回过期结果。
test "reference index cache invalidates after state change" {
  let box = expect(@loomdb.create_box("cache-test", agent_id="agent:a"))
  // 先加依赖（clock=1），引用尚不存在的 o2（下一个观测将得到编号 o2）。
  let _ = expect(box.add_dep("cache-test", "observation:o2"))
  // o2 尚不存在 → 悬空 1 条（本调用构建并缓存索引）。
  assert_eq(box.dangling_references().length(), 1)
  // 新增观测 → clock=2 → 编号 o2，状态变更后缓存必须失效，引用应可解析。
  let _ = expect(box.add_observation("t", "pass", "ok"))
  assert_eq(box.dangling_references().length(), 0)
  // dependencies() 复用同一缓存，应反映最新解析结果。
  assert_eq(box.dependencies(), ["observation:o2"])
}
