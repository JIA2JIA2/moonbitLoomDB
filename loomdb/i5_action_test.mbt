// ──────────────────────────────────────────────────────────────
// I5 行动/计划增强——子任务完成度、里程碑、截止时间。
// 三者走 SecuritySet 旁路（action_completion / action_milestone /
// action_due 分类），归约进旁路表，不进 canonical/stateHash。
// 测试锁定：①set_action_completion 生效 + 边界拒绝 ②set_action_milestone
// ③set_action_due ④plan_completion 均值 ⑤stateHash 不变（旁路契约）。
// ──────────────────────────────────────────────────────────────

///|
fn expect_box_i5(
  result : Result[@loomdb.Box, @loomdb.LoomError],
) -> @loomdb.Box {
  match result {
    Ok(box) => box
    Err(err) => abort("box op failed: \{err.code()}")
  }
}

///|
fn expect_event_i5(
  result : Result[@loomdb.Event, @loomdb.LoomError],
) -> @loomdb.Event {
  match result {
    Ok(event) => event
    Err(err) => abort("event op failed: \{err.code()}")
  }
}

///|
fn action_id_of(event : @loomdb.Event) -> String {
  match event.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => abort("expected action event")
  }
}

///|
// I5：set_action_completion 设置完成度 → action_views 读出 completion。
test "i5: set_action_completion stores ratio and reads back" {
  let box = expect_box_i5(
    @loomdb.create_box("i5-completion", agent_id="agent:i5"),
  )
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let _ = expect_event_i5(box.set_action_completion(action_id, 0.5))
  let actions = box.actions()
  assert_eq(actions.length(), 1)
  match actions[0].completion {
    Some(ratio) => assert_true(ratio > 0.49 && ratio < 0.51)
    None => assert_true(false)
  }
}

///|
// I5：完成度边界拒绝——<0 或 >1 报错。
test "i5: completion out of range rejected" {
  let box = expect_box_i5(@loomdb.create_box("i5-range", agent_id="agent:i5"))
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let low = box.set_action_completion(action_id, -0.1)
  match low {
    Err(InvalidCompletion) => ()
    _ => assert_true(false)
  }
  let high = box.set_action_completion(action_id, 1.5)
  match high {
    Err(InvalidCompletion) => ()
    _ => assert_true(false)
  }
  // 边界值 0.0 / 1.0 合法
  let _ = expect_event_i5(box.set_action_completion(action_id, 0.0))
  let _ = expect_event_i5(box.set_action_completion(action_id, 1.0))
}

///|
// I5：set_action_milestone 设置里程碑名 → action_views 读出 milestone。
test "i5: set_action_milestone stores name and reads back" {
  let box = expect_box_i5(
    @loomdb.create_box("i5-milestone", agent_id="agent:i5"),
  )
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let _ = expect_event_i5(
    box.set_action_milestone(action_id, "M1: 设计冻结"),
  )
  let actions = box.actions()
  assert_eq(actions.length(), 1)
  match actions[0].milestone {
    Some(name) => assert_eq(name, "M1: 设计冻结")
    None => assert_true(false)
  }
}

///|
// I5：空里程碑名被拒绝。
test "i5: blank milestone rejected" {
  let box = expect_box_i5(
    @loomdb.create_box("i5-milestone-blank", agent_id="agent:i5"),
  )
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let blank = box.set_action_milestone(action_id, "")
  match blank {
    Err(EmptyMilestone) => ()
    _ => assert_true(false)
  }
}

///|
// I5：set_action_due 设置截止时间 → action_views 读出 due_at。
test "i5: set_action_due stores ISO date and reads back" {
  let box = expect_box_i5(@loomdb.create_box("i5-due", agent_id="agent:i5"))
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let _ = expect_event_i5(box.set_action_due(action_id, "2027-01-15T00:00:00Z"))
  let actions = box.actions()
  assert_eq(actions.length(), 1)
  match actions[0].due_at {
    Some(iso) => assert_eq(iso, "2027-01-15T00:00:00Z")
    None => assert_true(false)
  }
}

///|
// I5：空截止时间被拒绝。
test "i5: blank due date rejected" {
  let box = expect_box_i5(
    @loomdb.create_box("i5-due-blank", agent_id="agent:i5"),
  )
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let blank = box.set_action_due(action_id, "")
  match blank {
    Err(EmptyDueDate) => ()
    _ => assert_true(false)
  }
}

///|
// I5：plan_completion = 该 plan 下所有行动完成度均值（done=1.0，未设=0.0）。
test "i5: plan_completion averages across plan actions" {
  let box = expect_box_i5(@loomdb.create_box("i5-plan", agent_id="agent:i5"))
  // 用 box.plan(goal) 生成 3 个串联行动（plan_id = plan:p1）
  let plan = expect(box.plan("finish feature"))
  let plan_id = plan.id
  // 取出 3 个 action id
  let ids : Array[String] = plan.nodes.map(fn(n) { n.action_id })
  assert_eq(ids.length(), 3)

  // 初始：全部 pending 且未设 completion → 均值 0.0
  let initial = box.plan_completion(plan_id)
  assert_true(initial < 0.01)

  // 给第一个设 0.5，第二个设 1.0，第三个保持 0.0 → 均值 = (0.5+1.0+0.0)/3 = 0.5
  let _ = expect_event_i5(box.set_action_completion(ids[0], 0.5))
  let _ = expect_event_i5(box.set_action_completion(ids[1], 1.0))
  let after = box.plan_completion(plan_id)
  // 0.5 <= after <= 0.51
  assert_true(after > 0.49 && after < 0.51)
}

///|
// I5：stateHash 契约——set_action_* 写旁路事件但不改 stateHash。
// 锁死：先 snapshot state_hash，set 后再取，必须一致。
test "i5: state_hash unchanged by bypass attributes" {
  let box = expect_box_i5(
    @loomdb.create_box("i5-statehash", agent_id="agent:i5"),
  )
  let event = expect_event_i5(box.add_action("k1", "write test", "P1"))
  let action_id = action_id_of(event)

  let before = box.state_hash()
  let _ = expect_event_i5(box.set_action_completion(action_id, 0.5))
  let _ = expect_event_i5(box.set_action_milestone(action_id, "M1"))
  let _ = expect_event_i5(box.set_action_due(action_id, "2027-01-01T00:00:00Z"))
  let after = box.state_hash()
  assert_eq(before, after)
}

///|
// I5：对不存在的 action_id 设旁路属性 → ActionNotFound。
test "i5: bypass attribute on unknown action rejected" {
  let box = expect_box_i5(@loomdb.create_box("i5-unknown", agent_id="agent:i5"))
  let r1 = box.set_action_completion("a999", 0.5)
  match r1 {
    Err(ActionNotFound) => ()
    _ => assert_true(false)
  }
  let r2 = box.set_action_milestone("a999", "M1")
  match r2 {
    Err(ActionNotFound) => ()
    _ => assert_true(false)
  }
  let r3 = box.set_action_due("a999", "2027-01-01")
  match r3 {
    Err(ActionNotFound) => ()
    _ => assert_true(false)
  }
}
