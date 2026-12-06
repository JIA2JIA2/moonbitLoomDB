///|
// ① 回归：任务依赖引用在跨 Agent 同号冲突时，应按“添加该依赖的 Agent”
// 优先解析，指向其自己的实体，而不是落到编号排序最小的另一个 Agent 实体。
test "task dependency resolves to adder agent on same-numbered collision" {
  // agent:z 的 o1 在排序上大于 agent:a 的 o1，故全局最小会选中 agent:a。
  let a = expect(@loomdb.create_box("dep-author", agent_id="agent:z"))
  let _ = expect(a.add_observation("t", "pass", "a ok"))
  let _ = expect(a.add_dep("dep-author", "observation:o1"))
  let b = expect(@loomdb.create_box("dep-author", agent_id="agent:a"))
  let _ = expect(b.add_observation("t", "pass", "b ok"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  // a 添加的依赖应指向 a 自己的观测（其展示编号因冲突变为 agent:z#o1）。
  assert_eq(merged.dependencies(), ["observation:agent:z#o1"])
}
