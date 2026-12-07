///|
// ④ 彻底版：plan() 生成的 PlanNode 携带稳定 storage_key（事件坐标）。
// merge 后持久化 action 的展示编号会改为 fallback，旧 PlanView 的 action_id 失效，
// 但按 storage_key 仍能唯一定位到 merge 后的对应 action。
test "plan snapshot locates actions by stable storage key after merge" {
  let a = expect(@loomdb.create_box("plan-storage", agent_id="agent:z"))
  let plan = expect(a.plan("g"))
  let b = expect(@loomdb.create_box("plan-storage", agent_id="agent:a"))
  let _ = expect(b.plan("h"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  let ids : Map[String, Bool] = Map([])
  let storage_count : Map[String, Int32] = Map([])
  // 仅统计持久化 action（storage_key 非空）；派生 action 的 storage_key 为空。
  for action in merged.actions() {
    if !action.storage_key.is_blank() {
      ids.set(action.id, true)
      let count = match storage_count.get(action.storage_key) {
        Some(value) => value
        None => 0
      }
      storage_count.set(action.storage_key, count + 1)
    }
  }
  // 旧方式失效：plan 当时的展示编号 a1 在 merge 后已不是任何持久化 action 的 id。
  assert_true(!ids.contains(plan.nodes[0].action_id))
  // 新方式有效：按 storage_key 在 merge 后仍唯一命中对应 action。
  for node in plan.nodes {
    match storage_count.get(node.storage_key) {
      Some(count) => assert_eq(count, 1)
      None => abort("storage key not found after merge: " + node.storage_key)
    }
  }
}
