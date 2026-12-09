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
  assert_eq(
    expect(again.context("agent:observer", "issue-exec")).observations.length(),
    2,
  )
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
    merged.complete_action(fix_id, {
      tool: "pytest",
      status: "pass",
      summary: "fixed and verified",
      task_ref: None,
      output_ref: None,
    }),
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
      ObservationAdded(_, _, "fail", "64/64 ok", _, _) =>
        fail_event_traced = true
      _ => ()
    }
  }
  assert_true(fail_event_traced)
  assert_eq(ctx.observations.length(), 3)

  // 落盘重开：JSONL 导出/导入路径。
  let reopened = expect(
    @loomdb.import_box(merged.export_text(), "agent:executor"),
  )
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
  // 完成保护 + 复测解决：complete_action 已回写同工具（pytest）成功观测，
  // 失败视为已解决 → 阻塞解除（未显式置状态时回落 open）；失败观测本身
  // 仍留存于观测视图与事件日志中可追溯（上方 reopened_fail 已断言）。
  assert_eq(expect(reopened.blockers("issue-exec")).length(), 0)
  assert_eq(reopened_ctx.status, "open")

  // 快照路径：保存 → 重新打开。
  let store = @loomdb.new_store()
  let persisted = expect(
    store.create_box("issue-exec", agent_id="agent:executor"),
  )
  let _ = expect(persisted.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(persisted.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(
    persisted.add_action("fix-pytest", "修复 pytest 失败: 64/64 ok", "P0"),
  )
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
  let exec_a = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let plan_a = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
  let _ = expect(exec_a.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(plan_a.add_observation("lint", "pass", "lint clean"))
  let forward = expect(@loomdb.merge_to_box(exec_a, plan_a))

  let exec_b = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let plan_b = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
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
/// Lamport，合并裁决由 compare_event 全序（clock→author→id）确定性给出
/// （"agent:planner" < "agent:executor" 使 done 先 apply、blocked 后 apply
/// 幸存——非「保留先合并者」，tie_determinism_test 正反双向实证），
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
/// 完成保护（v1.4 验收「无关成功不能将任务判为完成」）：成功方显式
/// set_task(status=done) 且 Lamport 更高时，只要失败观测未解决，任务仍
/// 判为 blocked、blockers() 可查；失败经 retract_observation 撤回（事件
/// 仍可追溯）后 done 恢复生效。单盒与合并语义一致，重放稳定。
test "scene2 acceptance: unresolved failure keeps task blocked despite explicit done" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let failed = expect(executor.add_observation("pytest", "fail", "64/64 ok"))
  let failed_id = match failed.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let _ = expect(executor.set_task("issue-exec", "status", "blocked"))
  let _ = expect(planner.add_observation("lint", "pass", "lint clean"))
  let _ = expect(planner.set_task("issue-plan", "status", "done"))
  // planner 侧多两次状态写入，使 done 事件的 Lamport 严格高于 blocked。
  let _ = expect(planner.set_task("issue-plan", "priority", "P0"))
  let _ = expect(planner.set_task("issue-plan", "status", "done"))
  let merged = expect(@loomdb.merge_to_box(executor, planner))
  // 未解决失败存在：更高 Lamport 的显式 done 不能把任务判为完成。
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  assert_eq(ctx.status, "blocked")
  let blockers = expect(merged.blockers("issue-exec"))
  assert_eq(blockers.length(), 1)
  // 消解后的失败观测 ID：executor 的 o1 与 planner 的 o1 同号，合并后
  // 按 author#o{clock} 消解，blockers 精确指向失败观测的存储实体。
  assert_eq(blockers[0].observation_id, "agent:executor#o1")
  assert_eq(blockers[0].summary, "64/64 ok")
  // 观测证据完整保留。
  assert_eq(ctx.observations.length(), 2)
  let mut fail_traced = false
  for observation in ctx.observations {
    if observation.status == "fail" && observation.summary == "64/64 ok" {
      fail_traced = true
    }
  }
  assert_true(fail_traced)
  // 反向合并对称：相同事件集无论方向，完成保护同样生效。
  let backward = expect(@loomdb.merge_to_box(planner, executor))
  let backward_ctx = expect(backward.context("agent:observer", "issue-plan"))
  assert_eq(backward_ctx.status, "blocked")
  assert_eq(expect(backward.blockers("issue-plan")).length(), 1)
  // 失败解决（retract；事件日志仍可追溯）后，显式 done 恢复生效。
  let _ = expect(merged.retract_observation(failed_id))
  assert_eq(
    expect(merged.context("agent:observer", "issue-exec")).status,
    "done",
  )
  assert_eq(expect(merged.blockers("issue-exec")).length(), 0)
  let mut fail_event_traced = false
  for event in merged.events() {
    match event.kind {
      ObservationAdded(_, _, "fail", "64/64 ok", _, _) =>
        fail_event_traced = true
      _ => ()
    }
  }
  assert_true(fail_event_traced)
}

///|
/// 单盒完成保护与重放稳定：agent 自己显式 done 但失败观测未解决时仍
/// blocked；retract 后 done 生效；export/import 重放后结论一致。
test "scene2 acceptance: explicit done with unresolved failure stays blocked locally" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let failed = expect(box.add_observation("pytest", "fail", "3 failed"))
  let failed_id = match failed.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let _ = expect(box.set_task("issue-42", "status", "done"))
  let ctx = expect(box.context("agent:planner", "issue-42"))
  assert_eq(ctx.status, "blocked")
  assert_eq(expect(box.blockers("issue-42")).length(), 1)
  let actions = expect(box.next("agent:planner", "issue-42"))
  let mut regression_seen = false
  for action in actions {
    if action.key == "write-regression-test" {
      regression_seen = true
      assert_true(action.reason.contains("3 failed"))
    }
  }
  assert_true(regression_seen)
  // 重放稳定：规则是纯派生读取，往返后结论一致。
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(
    expect(restored.context("agent:copy", "issue-42")).status,
    "blocked",
  )
  assert_eq(expect(restored.blockers("issue-42")).length(), 1)
  // 失败解决（retract）后 done 生效，失败事件仍可追溯。
  let _ = expect(box.retract_observation(failed_id))
  assert_eq(expect(box.context("agent:planner", "issue-42")).status, "done")
  assert_eq(expect(box.blockers("issue-42")).length(), 0)
  let mut fail_event_traced = false
  for event in box.events() {
    match event.kind {
      ObservationAdded(_, _, "fail", "3 failed", _, _) =>
        fail_event_traced = true
      _ => ()
    }
  }
  assert_true(fail_event_traced)
}

///|
/// 跨 taskId 合并的语义等价（v1.3 §9.4「合并后双方 stateHash 一致」的可比
/// 形式）：fork 出不同 taskId 的盒双向合并后 stateHash 因含 taskId 天然
/// 不同，equivalence_hash（taskId 归一化指纹）必须一致；重复合并后不变。
test "scene2 acceptance: cross taskId merge converges by equivalence hash" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let _ = expect(base.put_fact("repo", "buildTool", "pnpm"))
  // 第一组：executor ← planner（合并结果 taskId = issue-exec）
  let exec_a = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let plan_a = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(exec_a.set_policy("action", "suggest_fix_on_failure", true))
  let _ = expect(exec_a.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(plan_a.add_observation("lint", "pass", "lint clean"))
  let forward = expect(@loomdb.merge_to_box(exec_a, plan_a))
  // 第二组：planner ← executor（合并结果 taskId = issue-plan）
  let exec_b = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let plan_b = expect(base.fork("issue-plan", agent_id="agent:planner"))
  let _ = expect(exec_b.set_policy("action", "suggest_fix_on_failure", true))
  let _ = expect(exec_b.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(plan_b.add_observation("lint", "pass", "lint clean"))
  let backward = expect(@loomdb.merge_to_box(plan_b, exec_b))

  // stateHash 含 taskId，跨 taskId 不可比（设计事实）。
  assert_false(forward.state_hash() == backward.state_hash())
  // 语义等价指纹一致：除 taskId 归属外，合并结果状态语义相同。
  assert_eq(forward.equivalence_hash(), backward.equivalence_hash())
  // 与语义内容并列验证：双方 context 的观测数与 blockers 一致。
  assert_eq(
    expect(forward.context("agent:observer", "issue-exec")).observations.length(),
    2,
  )
  assert_eq(expect(forward.blockers("issue-exec")).length(), 1)
  assert_eq(expect(backward.blockers("issue-plan")).length(), 1)
  // 重复合并幂等：等价指纹与 stateHash 均不变。
  let again = expect(@loomdb.merge_to_box(forward, plan_a))
  assert_eq(again.equivalence_hash(), forward.equivalence_hash())
  assert_eq(again.state_hash(), forward.state_hash())
  // 同 taskId 双向合并：stateHash 本身即可比（既有语义），等价指纹同样相等。
  let shared_a = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let shared_b = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
  let _ = expect(shared_a.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(shared_b.add_observation("lint", "pass", "lint clean"))
  let forward_same = expect(@loomdb.merge_to_box(shared_a, shared_b))
  let shared_c = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let shared_d = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
  let _ = expect(shared_c.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect(shared_d.add_observation("lint", "pass", "lint clean"))
  let backward_same = expect(@loomdb.merge_to_box(shared_d, shared_c))
  assert_eq(forward_same.state_hash(), backward_same.state_hash())
  assert_eq(forward_same.equivalence_hash(), backward_same.equivalence_hash())
}

///|
/// 跨作者复测解决（真实协作闭环：Executor 修复 Planner 发现的失败）：
/// 失败观测之后（事件全序）存在同工具成功观测即解决——无论作者是否
/// 相同；不同工具的成功不计入（无关成功不遮失败）。旧数据兼容键
/// （o{clock}，无作者信息）无法定位事件，保守按未解决处理。
test "scene2 acceptance: cross author same tool retest resolves failure" {
  let planner = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
  let _ = expect(planner.add_observation("pytest", "fail", "3 failed"))
  let executor = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let _ = expect(executor.put_fact("env", "node", "v20"))
  let _ = expect(
    executor.add_observation("pytest", "pass", "3 fixed after patch"),
  )
  let merged = expect(@loomdb.merge_to_box(planner, executor))
  // 修复前：未解决失败 → done 保持 blocked。
  let _ = expect(merged.set_task("issue-shared", "status", "done"))
  // 修复回写（executor 的 pass 在事件序上位于 planner 的 fail 之后）→
  // 失败解决 → done 生效；失败观测仍留存可追溯。
  assert_eq(
    expect(merged.context("agent:planner", "issue-shared")).status,
    "done",
  )
  assert_eq(expect(merged.blockers("issue-shared")).length(), 0)
  let ctx = expect(merged.context("agent:planner", "issue-shared"))
  let mut fail_traced = false
  let mut pass_traced = false
  for observation in ctx.observations {
    if observation.status == "fail" && observation.summary == "3 failed" {
      fail_traced = true
    }
    if observation.status == "pass" &&
      observation.summary == "3 fixed after patch" {
      pass_traced = true
    }
  }
  assert_true(fail_traced)
  assert_true(pass_traced)
  // 反例：成功观测在失败之前（事件序更早）不构成解决——planner 侧
  // 之后新写失败观测，任务回到 blocked，完成保护恢复。
  let _ = expect(merged.add_observation("pytest", "fail", "regression"))
  let _ = expect(merged.set_task("issue-shared", "status", "done"))
  assert_eq(
    expect(merged.context("agent:planner", "issue-shared")).status,
    "blocked",
  )
  // blockers 按既有语义列出全部失败观测：历史失败（3 failed，已解决仍
  // 留存追溯）+ 新失败（regression，未解决触发完成保护）共 2 条。
  assert_eq(expect(merged.blockers("issue-shared")).length(), 2)
  // 重放稳定：export/import 后结论一致。
  let restored = expect(@loomdb.import_box(merged.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), merged.state_hash())
  assert_eq(
    expect(restored.context("agent:copy", "issue-shared")).status,
    "blocked",
  )
}

///|
/// 旧数据兼容键（compact 基座以逻辑编号 o{clock} 为观测键，无作者信息）
/// 下的复测解决：事件已随 compact 归入 base、事件级序证据不可得——
/// 双方同为旧键时退化用存储键时钟序判定（同作者同基座 clock 序=事件
/// 序），done 生效；与事件坐标键混合（证据不可比）保守按未解决。
test "scene2 acceptance: retest resolution survives compaction legacy keys" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_observation("pytest", "fail", "3 failed"))
  let _ = expect(box.add_observation("pytest", "pass", "3 fixed after patch"))
  let third = expect(box.put_fact("env", "node", "v20"))
  // compact 移除全部既有事件：fail/pass 观测退化为旧逻辑编号键（同形
  // 态，clock 序保留事件先后）。
  let _ = expect(box.compact(at=third.id))
  let _ = expect(box.set_task("issue-42", "status", "done"))
  assert_eq(expect(box.context("agent:planner", "issue-42")).status, "done")
  assert_eq(expect(box.blockers("issue-42")).length(), 0)
  let ctx = expect(box.context("agent:planner", "issue-42"))
  assert_eq(ctx.observations.length(), 2)
  // 重放稳定：compact 盒 export/import（base 段往返）后结论与 stateHash 一致。
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(expect(restored.context("agent:copy", "issue-42")).status, "done")
  assert_eq(expect(restored.blockers("issue-42")).length(), 0)
}

///|
/// compact 后混合形态：失败观测事件已归入 base（不在数组），解决观测
/// 事件在保留段——compact 移除语义（≤at 进 base）本身给出序证据
/// （保留段事件必然晚于 base 内事件），复测解决成立，done 生效。
test "scene2 acceptance: retest resolution with base bound observation and retained evidence" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let failed = expect(box.add_observation("pytest", "fail", "3 failed"))
  // compact 移除 fail 事件：fail 观测归入 base（键保留 author#clock）。
  let _ = expect(box.compact(at=failed.id))
  let _ = expect(box.add_observation("pytest", "pass", "3 fixed after patch"))
  let _ = expect(box.set_task("issue-42", "status", "done"))
  // pass 事件在保留段 ⟹ pass 晚于 base 内的 fail：键时钟序判定解决。
  assert_eq(expect(box.context("agent:planner", "issue-42")).status, "done")
  assert_eq(expect(box.blockers("issue-42")).length(), 0)
  // 历史失败仍可追溯。
  let ctx = expect(box.context("agent:planner", "issue-42"))
  assert_eq(ctx.observations.length(), 2)
}

///|
/// 保守边界：跨作者双方事件都已归入 base（fork 并行，键时钟不可比），
/// 键时钟序不构成解决证据——完成保护保守生效，可用 retract 解除。
test "scene2 acceptance: cross author both in base stays conservative" {
  let planner = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
  let _ = expect(planner.add_observation("pytest", "fail", "3 failed"))
  let executor = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let _ = expect(
    executor.add_observation("pytest", "pass", "3 fixed after patch"),
  )
  let _ = expect(executor.put_fact("env", "node", "v20"))
  let merged = expect(@loomdb.merge_to_box(planner, executor))
  let last = expect(merged.put_fact("env", "os", "linux"))
  // compact 移除全部事件：跨作者 fail/pass 键时钟（同 clock）不可比。
  let _ = expect(merged.compact(at=last.id))
  let _ = expect(merged.set_task("issue-shared", "status", "done"))
  assert_eq(
    expect(merged.context("agent:planner", "issue-shared")).status,
    "blocked",
  )
  assert_eq(expect(merged.blockers("issue-shared")).length(), 1)
  // 显式 retract 解除保守阻塞（事件日志仍可追溯）。
  let legacy_id = expect(merged.context("agent:planner", "issue-shared")).observations[0].id
  let _ = expect(merged.retract_observation(legacy_id))
  assert_eq(
    expect(merged.context("agent:planner", "issue-shared")).status,
    "done",
  )
}
