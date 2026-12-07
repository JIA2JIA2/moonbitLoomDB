///|
// P0-4：apply_events_incremental 应与全量 rebuild 等价（含 decision 多作者同号、
// 逆序输入）。修复前不做 decision_ids 排序/引用重写，state_hash 会与全量不一致。
test "apply_events_incremental equals full rebuild under reversed multi-author input" {
  let a = expect(@loomdb.create_box("p0-inc", agent_id="agent:a"))
  let _ = expect(a.add_decision("qa", "ca", "ra"))
  let b = expect(@loomdb.create_box("p0-inc", agent_id="agent:b"))
  let _ = expect(b.add_decision("qb", "cb", "rb"))
  // merged 是经全量 rebuild 的权威结果。
  let merged = expect(@loomdb.merge_to_box(a, b))
  let evs = merged.events()
  // 逆序输入，制造 decision_ids 应用顺序与 storage_key 排序不一致。
  let rev : Array[@loomdb.Event] = []
  let mut i = evs.length() - 1
  while i >= 0 {
    rev.push(evs[i])
    i = i - 1
  }
  let inc = expect(@loomdb.create_box("p0-inc", agent_id="agent:a"))
  let _ = inc.apply_events_incremental(rev)
  assert_eq(inc.state_hash(), merged.state_hash())
}
