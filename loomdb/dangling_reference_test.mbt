///|
// ② 边界锁定：当引用指向的实体从未存在时，无法凭空修复，应保留原值
// （不崩溃、不被误改），且合并/compact 后 state_hash 稳定。
// 注意：这不是“悬空”（悬空是曾存在后被改名/删除）；目标从未存在只能降级保留。
test "unresolved references are preserved when targets never existed" {
  let a = expect(@loomdb.create_box("dangling-refs", agent_id="agent:a"))
  // 决策依赖不存在的观测
  let _ = expect(a.add_decision("q", "c", "r", depends_on=["observation:o99"]))
  // 动作依赖不存在的动作
  let _ = expect(a.add_action("k", "d", "P0", depends_on=["a99"]))
  // 观测的 output_ref 指向不存在的产物
  let _ = expect(
    a.add_observation("t", "pass", "ok", output_ref="artifact:artifact:zzz"),
  )
  // 任务依赖指向不存在的实体
  let _ = expect(a.add_dep("dangling-refs", "observation:o99"))
  let _ = expect(a.add_dep("dangling-refs", "task:t1"))

  let before_hash = a.state_hash()
  let b = expect(@loomdb.create_box("dangling-refs", agent_id="agent:b"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  assert_eq(merged.state_hash(), before_hash)

  // 决策依赖保留原值
  let ctx = expect(merged.context("agent:observer", "dangling-refs"))
  assert_eq(ctx.decisions[0].depends_on, ["observation:o99"])
  // 观测 output_ref 保留原值
  let mut found_ref = false
  for observation in ctx.observations {
    match observation.output_ref {
      Some(reference) => {
        assert_eq(reference, "artifact:artifact:zzz")
        found_ref = true
      }
      None => ()
    }
  }
  assert_true(found_ref)
  // 任务依赖保留原值
  let deps = merged.dependencies()
  assert_eq(deps.length(), 2)
  assert_true(deps.contains("observation:o99"))
  assert_true(deps.contains("task:t1"))
  // 动作依赖保留原值
  let mut found_action_dep = false
  for action in merged.actions() {
    if action.key == "k" {
      assert_eq(action.depends_on, ["a99"])
      found_action_dep = true
    }
  }
  assert_true(found_action_dep)

  // compact 后仍保留且 hash 稳定
  let _ = expect(merged.compact())
  assert_eq(merged.state_hash(), before_hash)
  assert_true(merged.dependencies().contains("observation:o99"))
  assert_true(merged.dependencies().contains("task:t1"))
}
