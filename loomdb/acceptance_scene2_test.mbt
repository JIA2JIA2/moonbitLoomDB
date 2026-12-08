// 需求 1 验收：初审场景 2（两个 Agent 独立写观测后合并）全链路复验。
// 对应 v1.4 §5「必须证明的验收结果」与 v1.3 §9.4 复验标准。

///|
/// 最小复现：两个 Agent 从同一 base fork、独立写入观测（一失败一成功）后合并。
/// v1.3 §9.4：两条 ObservationAdded 均在日志中；业务编号不同且重放稳定；
/// context 并列可见；blockers() 返回失败观测；next() 生成修复动作；
/// 双方 stateHash 一致；重复 merge 幂等。
test "scene2 acceptance: fail and pass observations survive merge and drive blockers and next" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let _ = expect(base.put_fact("repo", "buildTool", "pnpm"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let failed = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let passed = expect(planner.add_observation("lint", "pass", "lint clean"))
  let _ = expect(executor.set_policy("action", "suggest_fix_on_failure", true))
  let failed_id = match failed.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let passed_id = match passed.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  // 碰撞前提：两个 Agent 独立生成的本地观测编号相同。
  assert_eq(failed_id, passed_id)

  let merged = expect(@loomdb.merge_to_box(executor, planner))
  // 1) 事件日志中两条 ObservationAdded 均存在。
  let mut obs_events = 0
  for event in merged.events() {
    match event.kind {
      ObservationAdded(_, _, _, _, _, _) => obs_events = obs_events + 1
      _ => ()
    }
  }
  assert_eq(obs_events, 2)
  // 2) context 中两条观测并列可见，消解后的业务编号互不相同且保留双方内容。
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  assert_eq(ctx.observations.length(), 2)
  let ids : Map[String, Bool] = Map([])
  let mut fail_seen = false
  let mut pass_seen = false
  let mut failed_resolved_id = ""
  for observation in ctx.observations {
    assert_false(ids.contains(observation.id))
    ids.set(observation.id, true)
    if observation.status == "fail" {
      fail_seen = true
      failed_resolved_id = observation.id
      assert_eq(observation.tool, "pytest")
      assert_eq(observation.summary, "64/64 ok")
    }
    if observation.status == "pass" {
      pass_seen = true
      assert_eq(observation.tool, "lint")
      assert_eq(observation.summary, "lint clean")
    }
  }
  assert_true(fail_seen)
  assert_true(pass_seen)
  // 3) 失败观测未被成功观测带偏：状态 blocked、blockers() 指向失败观测。
  assert_eq(ctx.status, "blocked")
  let blockers = expect(merged.blockers("issue-exec"))
  assert_eq(blockers.length(), 1)
  assert_eq(blockers[0].observation_id, failed_resolved_id)
  assert_eq(blockers[0].summary, "64/64 ok")
  // 4) next() 生成有依据的修复待办（reason 引用失败观测摘要）。
  let actions = expect(merged.next("agent:executor", "issue-exec"))
  let mut fix_reason_seen = false
  for action in actions {
    if action.key == "write-regression-test" || action.key == "suggest-fix" {
      assert_true(action.reason.contains("64/64 ok"))
      fix_reason_seen = true
    }
  }
  assert_true(fix_reason_seen)
  // 5) 重放稳定：export/import 重开后编号不变、结论不变。
  let reopened = expect(@loomdb.import_box(merged.export_text(), "agent:copy"))
  assert_eq(reopened.state_hash(), merged.state_hash())
  let reopened_ctx = expect(reopened.context("agent:observer", "issue-exec"))
  assert_eq(reopened_ctx.observations.length(), 2)
  for observation in reopened_ctx.observations {
    assert_true(ids.contains(observation.id))
  }
  assert_eq(expect(reopened.blockers("issue-exec")).length(), 1)
  // 6) 反向合并内容等价（跨 taskId 的 stateHash 因含 taskId 不可比）；
  //    同 taskId 下的顺序无关性与收敛由「same event set merged in either
  //    order」测试以 stateHash 证明。
  let backward = expect(@loomdb.merge_to_box(planner, executor))
  let backward_ctx = expect(backward.context("agent:observer", "issue-plan"))
  assert_eq(backward_ctx.observations.length(), 2)
  assert_eq(backward_ctx.status, "blocked")
  assert_eq(expect(backward.blockers("issue-plan")).length(), 1)
  //    重复合并幂等：同 taskId 结果 stateHash 不变。
  let again = expect(@loomdb.merge_to_box(merged, planner))
  assert_eq(again.state_hash(), merged.state_hash())
  assert_eq(expect(again.context("agent:observer", "issue-exec")).observations.length(), 2)
}

///|
/// 完整链路：独立写入 → 合并 → 查失败 → 生成待办 → 执行回写 → 重新打开。
/// v1.4 验收：成功完成的动作不再出现在待办中，历史失败仍可追溯。
test "scene2 acceptance: full loop merge then blockers then fix write-back then reopen" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(planner.add_observation("lint", "pass", "lint clean"))
  let merged = expect(@loomdb.merge_to_box(executor, planner))

  // 查失败 → 生成待办（依据失败观测）。
  let blockers = expect(merged.blockers("issue-exec"))
  assert_eq(blockers.length(), 1)
  let fix = expect(
    merged.add_action(
      "fix-pytest",
      "修复 pytest 失败: " + blockers[0].summary,
      "P0",
    ),
  )
  let fix_id = match fix.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => abort("expected action event")
  }
  // 待办出现在 next() 中且引用失败依据。
  let mut pending_seen = false
  for action in expect(merged.next("agent:executor", "issue-exec")) {
    if action.key == "fix-pytest" {
      pending_seen = true
      assert_true(action.description.contains("64/64 ok"))
    }
  }
  assert_true(pending_seen)

  // 执行回写：修复动作以成功观测收尾。
  let _ = expect(
    merged.complete_action(
      fix_id,
      {
        tool: "pytest",
        status: "pass",
        summary: "fixed and verified",
        task_ref: None,
        output_ref: None,
      },
    ),
  )
  // 成功完成的动作不再出现在待办中。
  for action in expect(merged.next("agent:executor", "issue-exec")) {
    assert_false(action.key == "fix-pytest" && action.status != "done")
  }
  // 历史失败仍可追溯：观测视图与事件日志都保留原失败记录。
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  let mut fail_traced = false
  for observation in ctx.observations {
    if observation.status == "fail" && observation.summary == "64/64 ok" {
      fail_traced = true
    }
  }
  assert_true(fail_traced)
  let mut fail_event_traced = false
  for event in merged.events() {
    match event.kind {
      ObservationAdded(_, _, "fail", "64/64 ok", _, _) => fail_event_traced = true
      _ => ()
    }
  }
  assert_true(fail_event_traced)
  assert_eq(ctx.observations.length(), 3)

  // 落盘重开：JSONL 导出/导入路径。
  let reopened = expect(@loomdb.import_box(merged.export_text(), "agent:executor"))
  assert_eq(reopened.state_hash(), merged.state_hash())
  let reopened_ctx = expect(reopened.context("agent:observer", "issue-exec"))
  assert_eq(reopened_ctx.observations.length(), 3)
  let mut reopened_fail = false
  for observation in reopened_ctx.observations {
    if observation.status == "fail" && observation.summary == "64/64 ok" {
      reopened_fail = true
    }
  }
  assert_true(reopened_fail)
  let mut reopened_fix_done = false
  for action in expect(reopened.next("agent:executor", "issue-exec")) {
    if action.key == "fix-pytest" {
      assert_eq(action.status, "done")
      reopened_fix_done = true
    }
  }
  // done 动作不在 next() 的待办输出里（next 过滤 done）。
  assert_false(reopened_fix_done)
  assert_eq(expect(reopened.blockers("issue-exec")).length(), 1)

  // 快照路径：保存 → 重新打开。
  let store = @loomdb.new_store()
  let persisted = expect(store.create_box("issue-exec", agent_id="agent:executor"))
  let _ = expect(persisted.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(persisted.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(persisted.add_action("fix-pytest", "修复 pytest 失败: 64/64 ok", "P0"))
  let snapshot = expect(store.snapshot("issue-exec"))
  let restored = expect(snapshot.restore(agent_id="agent:executor"))
  assert_eq(restored.state_hash(), persisted.state_hash())
  assert_eq(expect(restored.blockers("issue-exec")).length(), 1)
  let mut restored_pending = false
  for action in expect(restored.next("agent:executor", "issue-exec")) {
    if action.key == "fix-pytest" {
      restored_pending = true
    }
  }
  assert_true(restored_pending)
}

///|
/// 相同事件集、不同合并顺序：结果收敛且 stateHash 一致（v1.4 验收 4）。
/// 同 taskId 双盒（各自独立从 0 起钟 → 本地观测编号碰撞）正向/反向合并。
test "scene2 acceptance: same event set merged in either order converges" {
  let exec_a = expect(@loomdb.create_box("issue-shared", agent_id="agent:executor"))
  let plan_a = expect(@loomdb.create_box("issue-shared", agent_id="agent:planner"))
  let _ = expect(exec_a.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(plan_a.add_observation("lint", "pass", "lint clean"))
  let forward = expect(@loomdb.merge_to_box(exec_a, plan_a))

  let exec_b = expect(@loomdb.create_box("issue-shared", agent_id="agent:executor"))
  let plan_b = expect(@loomdb.create_box("issue-shared", agent_id="agent:planner"))
  let _ = expect(plan_b.add_observation("lint", "pass", "lint clean"))
  let _ = expect(exec_b.add_observation("pytest", "fail", "64/64 ok"))
  let backward = expect(@loomdb.merge_to_box(plan_b, exec_b))

  assert_eq(forward.state_hash(), backward.state_hash())
  for merged in [forward, backward] {
    let ctx = expect(merged.context("agent:observer", "issue-shared"))
    assert_eq(ctx.observations.length(), 2)
    assert_eq(ctx.status, "blocked")
    assert_eq(expect(merged.blockers("issue-shared")).length(), 1)
  }
}

///|
/// 无关成功观测不会把任务判为完成：planner 只写成功观测（不改状态），
/// 合并后 executor 的失败观测仍使任务 blocked，blockers() 仍可查。
test "scene2 acceptance: unrelated success observation does not judge task done" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(planner.add_observation("lint", "pass", "lint clean"))
  let merged = expect(@loomdb.merge_to_box(executor, planner))
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  // 成功观测存在，但未显式宣告完成时任务仍被失败观测阻塞。
  assert_eq(ctx.status, "blocked")
  assert_eq(expect(merged.blockers("issue-exec")).length(), 1)
  assert_eq(ctx.observations.length(), 2)
}

///|
/// 行为固化：若成功方显式 set_task(status=done) 且与失败方 blocked 同
/// Lamport，合并 tie 保留先合并者（executor 的 blocked 幸存），
/// 失败观测未被显式 done 遮掉；观测证据完整保留。
test "scene2 acceptance: explicit done at same lamport keeps blocked state" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(executor.set_task("issue-exec", "status", "blocked"))
  let _ = expect(planner.add_observation("lint", "pass", "lint clean"))
  let _ = expect(planner.set_task("issue-plan", "status", "done"))
  let merged = expect(@loomdb.merge_to_box(executor, planner))
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  // 同 Lamport tie 保留先合并者：blocked 幸存，失败观测仍可查。
  assert_eq(ctx.status, "blocked")
  assert_eq(expect(merged.blockers("issue-exec")).length(), 1)
  // 观测证据完整保留。
  assert_eq(ctx.observations.length(), 2)
  let mut fail_traced = false
  for observation in ctx.observations {
    if observation.status == "fail" && observation.summary == "64/64 ok" {
      fail_traced = true
    }
  }
  assert_true(fail_traced)
}

///|
/// 行为固化（边界）：成功方显式 done 且 Lamport 更高时，任务状态字段按
/// LWW 裁决为 done——这是 v1.3 表格「Lamport 定先后」的既有协作语义
/// （显式生命周期写入可 reopen/complete 任务，blockers_test:32 已固化
/// 显式 open 清除阻塞）。但失败观测的事件与上下文证据仍完整保留，
/// 不会从日志中消失。
test "scene2 acceptance: explicit done with higher lamport wins status but keeps failure evidence" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(executor.set_task("issue-exec", "status", "blocked"))
  let _ = expect(planner.add_observation("lint", "pass", "lint clean"))
  let _ = expect(planner.set_task("issue-plan", "status", "done"))
  // planner 侧多一次状态写入，使 done 事件的 Lamport 严格高于 blocked。
  let _ = expect(planner.set_task("issue-plan", "priority", "P0"))
  let _ = expect(planner.set_task("issue-plan", "status", "done"))
  let merged = expect(@loomdb.merge_to_box(executor, planner))
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  // LWW：更高 Lamport 的显式 done 胜出（协作语义，非编号碰撞缺陷）。
  assert_eq(ctx.status, "done")
  // 失败观测证据仍完整保留在日志与上下文中，可追溯。
  assert_eq(ctx.observations.length(), 2)
  let mut fail_traced = false
  for observation in ctx.observations {
    if observation.status == "fail" && observation.summary == "64/64 ok" {
      fail_traced = true
    }
  }
  assert_true(fail_traced)
  let mut fail_event_traced = false
  for event in merged.events() {
    match event.kind {
      ObservationAdded(_, _, "fail", "64/64 ok", _, _) => fail_event_traced = true
      _ => ()
    }
  }
  assert_true(fail_event_traced)
}
