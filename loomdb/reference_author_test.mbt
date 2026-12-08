///|
// ① 彻底版：引用支持 @author 显式限定，用于跨 Agent 主动引用“对方”的同号实体。
// 场景：agent:a 的决定引用 agent:b 的 o1（与 a 自己的 o1 同号）。
// 无 @ 时按源作者优先会错误指向 a 自己的 o1；带 @agent:b 应精确指向 b 的 o1。
test "reference with explicit @author resolves to that agent entity" {
  let a = expect(@loomdb.create_box("ref-author", agent_id="agent:a"))
  let _ = expect(a.add_observation("t", "pass", "a ok"))
  // a 的决定显式引用 b 的观测（author 限定）。
  let _ = expect(
    a.add_decision("q", "c", "r", depends_on=["observation:o1@agent:b"]),
  )
  let b = expect(@loomdb.create_box("ref-author", agent_id="agent:b"))
  let _ = expect(b.add_observation("t", "pass", "b ok"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  let ctx = expect(merged.context("agent:observer", "ref-author"))
  let mut found = false
  for decision in ctx.decisions {
    if decision.question == "q" {
      // b 的 o1 因冲突失去原始编号，展示编号为 agent:b#o1。
      assert_eq(decision.depends_on, ["observation:agent:b#o1"])
      found = true
    }
  }
  assert_true(found)
}
