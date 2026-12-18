// ──────────────────────────────────────────────────────────────
// B5 compact 减少 rebuild：派生状态就绪契约下，切分后的最终状态就是主盒
// 现有状态（replay(new_base ++ suffix) == replay(ordered) 数学等价——
// compact 的 hash 不变契约正是此等价）——rebuild #2 可跳过：仅切换
// events/base + 三件套同步 + event_index 失效 + hash 缓存回填。
// 路径命中以 profile 计数锁死（ready 分支 rebuild 1 次 vs 现状 2 次）；
// stateHash 前后一致断言保留。
// ──────────────────────────────────────────────────────────────

///|
/// compact 解包辅助
fn unwrap_box_report(
  result : Result[CompactReport, LoomError],
) -> CompactReport {
  match result {
    Ok(report) => report
    Err(err) => abort("compact failed: \{err.code()}")
  }
}

///|
test "compact ready path skips second rebuild (profile-locked)" {
  let a = unwrap_box(create_box("b5-full", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let hash_before = a.state_hash()
  profile_reset()
  profile_gate.val = true
  let report = unwrap_box_report(a.compact())
  profile_gate.val = false
  // 路径锁死：ready 分支只跑 prefix 归约一次 rebuild（现状为 2 次）
  assert_eq(stages_calls("rebuild"), 1)
  assert_eq(report.removed, 10)
  assert_eq(report.kept, 0)
  // hash 前后一致断言保留
  assert_eq(a.state_hash(), hash_before)
  // 三件套自洽：events 已切为 suffix（空），后续 append 正常工作
  unwrap_event(a.put_fact("after", "pa", "va"))
  assert_eq(a.events().length(), 1)
  // compact 后状态仍是 hash 不变的（新事件计入）
  let full = unwrap_box(create_box("b5-full", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(full.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  unwrap_event(full.put_fact("after", "pa", "va"))
  assert_eq(a.state_hash(), full.state_hash())
  profile_reset()
}

///|
test "compact at split point keeps derived state and hash (ready path)" {
  let a = unwrap_box(create_box("b5-at", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let hash_before = a.state_hash()
  // at 切点：prefix 6 / suffix 4——suffix 状态贡献已在主盒派生状态里
  profile_reset()
  profile_gate.val = true
  let report = unwrap_box_report(a.compact(at="E6"))
  profile_gate.val = false
  assert_eq(stages_calls("rebuild"), 1)
  assert_eq(report.removed, 6)
  assert_eq(report.kept, 4)
  assert_eq(a.state_hash(), hash_before)
  // 切分后可继续写且与全量路径一致（事件序 = 原 10 条 + 新 1 条）
  unwrap_event(a.put_fact("after", "pa", "va"))
  let full = unwrap_box(create_box("b5-at", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(full.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  unwrap_event(full.put_fact("after", "pa", "va"))
  assert_eq(a.state_hash(), full.state_hash())
  profile_reset()
}

///|
test "compact correctness independent of main box replay state (prefix-box isolation)" {
  // prefix_box 独立归约：主盒派生状态全程不被碰——即使主盒 replay 进度
  // 被外部篡改（模拟任何未走标准写路径的注入），compact 仍正确且 hash
  // 不变（归约在独立盒完成，主盒只切引用）。
  let a = unwrap_box(create_box("b5-def", agent_id="agent:planner"))
  for i in 1..<=6 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let hash_before = a.state_hash()
  a.replayed_count = a.replayed_count - 1
  profile_reset()
  profile_gate.val = true
  let report = unwrap_box_report(a.compact())
  profile_gate.val = false
  // 路径锁死：prefix_box 归约是唯一 rebuild（现状 #2 已消除）
  assert_eq(stages_calls("rebuild"), 1)
  assert_eq(report.removed, 6)
  assert_eq(a.state_hash(), hash_before)
  profile_reset()
}

///|
test "double compact and read-after-compact remain consistent" {
  let a = unwrap_box(create_box("b5-double", agent_id="agent:planner"))
  for i in 1..<=8 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  unwrap_event(a.set_task("b5-double", "status", "open"))
  let hash_before = a.state_hash()
  let _ = unwrap_box_report(a.compact())
  // 二次 compact（base 已存在——dropped_before 累计路径）
  let _ = unwrap_box_report(a.compact())
  assert_eq(a.state_hash(), hash_before)
  // 读路径健康：timeline / context / 查询在切分后仍一致
  assert_eq(a.timeline().length(), 0)
  let ctx = unwrap_ctx(a.context("agent:planner", "b5-double"))
  assert_true(ctx.facts.length() > 0)
  // 切分后写入 → 查询正常
  unwrap_event(a.put_fact("s9", "p9", "v9"))
  let ctx2 = unwrap_ctx(a.context("agent:planner", "b5-double"))
  assert_true(ctx2.facts.length() > 0)
}
