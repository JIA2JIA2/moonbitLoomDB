///|
// ④ 兜底：plan() 返回的 PlanView 的 action_id 必须与当刻 actions() 中的
// 实际展示编号一致；非冲突合并后仍应可在 actions() 中定位到。
test "plan node action ids match actions at call time" {
  let box = expect(@loomdb.create_box("plan-consistent", agent_id="agent:a"))
  let plan = expect(box.plan("g"))
  let ids : Map[String, Bool] = Map([])
  for action in box.actions() {
    ids.set(action.id, true)
  }
  for node in plan.nodes {
    assert_true(ids.contains(node.action_id))
  }
}

///|
test "plan snapshot ids stay valid after a non-conflicting merge" {
  let a = expect(@loomdb.create_box("plan-snapshot", agent_id="agent:a"))
  let plan = expect(a.plan("g"))
  let b = expect(@loomdb.create_box("plan-snapshot", agent_id="agent:b"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let ids : Map[String, Bool] = Map([])
  for action in merged.actions() {
    ids.set(action.id, true)
  }
  for node in plan.nodes {
    assert_true(ids.contains(node.action_id))
  }
}
