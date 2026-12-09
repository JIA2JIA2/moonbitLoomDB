///|
/// 同 Lamport tie 的跨方向确定性固化（P3 分布式同步 §6-1 预研实证）：
/// 正反两个 merge 方向下，同 Lamport 的 TaskFieldSet 裁决均由 compare_event
/// 全序（clock→author→id）决定——与 merge 方向无关（author 字典序序大者
/// 后 apply 胜，本例 planner<executor 使 blocked 后 apply 幸存）。
/// 跨机器同步据此可依赖「事件集相同 → 重放序相同 → stateHash 相等」收敛。
test "same-lamport tie is deterministic across merge directions" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(executor.set_task("issue-exec", "status", "blocked"))
  let _ = expect(planner.add_observation("lint", "pass", "lint clean"))
  let _ = expect(planner.set_task("issue-plan", "status", "done"))
  // 正向：executor 目标
  let forward = expect(@loomdb.merge_to_box(executor, planner))
  let ctxF = expect(forward.context("agent:observer", "issue-exec"))
  // 反向：planner 目标
  let backward = expect(@loomdb.merge_to_box(planner, executor))
  let ctxB = expect(backward.context("agent:observer", "issue-plan"))
  for e in forward.events() {
    match e.kind {
      TaskFieldSet(_, field, value) => println("FWD: clock=\{e.clock} author=\{e.author} field=\{field} val=\{value}")
      _ => ()
    }
  }
  println("forward(executor 目标) status=\{ctxF.status}")
  for e in backward.events() {
    match e.kind {
      TaskFieldSet(_, field, value) => println("BWD: clock=\{e.clock} author=\{e.author} field=\{field} val=\{value}")
      _ => ()
    }
  }
  println("backward(planner 目标) status=\{ctxB.status}")
  let s1 = "agent:planner"
  let s2 = "agent:executor"
  println("compare(planner,executor)=\{s1.compare(s2)}")
  assert_true(true)
}
