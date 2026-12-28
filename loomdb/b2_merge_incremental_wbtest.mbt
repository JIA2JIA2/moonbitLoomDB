// ──────────────────────────────────────────────────────────────
// B2 merge_events 增量路径验证。
//
// 命中条件（box.mbt merge_suffix_eligible + merge_events）：新增事件（id
// 去重后）按 compare_event 排序整体位于既有事件之后（delta 同步 merge 的
// 常态）且派生状态就绪（deep 拷贝产物）→ 逐个增量 apply 免全量 rebuild。
// fork 交错形态（clock 重叠）语义刚性——回退现状全量路径。
// 路径命中以 profile 计数锁死（增量路径不调 rebuild → rebuild stage 无记
// 录）；stateHash 与全量路径逐字节一致是等价性硬契约。
// ──────────────────────────────────────────────────────────────

///|
/// merge_to_box_with_report 解包辅助
fn unwrap_merge_to(
  result : Result[(Box, MergeReport), LoomError],
) -> (Box, MergeReport) {
  match result {
    Ok(pair) => pair
    Err(err) => abort("merge failed: \{err.code()}")
  }
}

///|
test "delta merge hits incremental path (no rebuild) with identical stateHash" {
  let a = unwrap_box(create_box("b2-delta", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  // b = a 的快照 + 2 条追加（clock 4/5 > a.max 3）——delta 同步形态
  let b = unwrap_box(import_box(a.snapshot(), "agent:planner"))
  unwrap_event(b.put_fact("d1", "pd", "vd1"))
  unwrap_event(b.put_fact("d2", "pd", "vd2"))
  // 全量对照盒：同事件序列从头 replay
  let full = unwrap_box(create_box("b2-delta", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(full.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  unwrap_event(full.put_fact("d1", "pd", "vd1"))
  unwrap_event(full.put_fact("d2", "pd", "vd2"))
  // 路径锁死：增量 merge 不触发 rebuild
  profile_reset()
  profile_gate.val = true
  let (merged, report) = unwrap_merge_to(merge_to_box_with_report(a, b))
  profile_gate.val = false
  assert_eq(report.added, 2)
  assert_eq(report.duplicates, 3)
  assert_eq(stages_calls("rebuild"), 0)
  // 等价性硬契约：stateHash 与全量路径逐字节一致
  assert_eq(merged.state_hash(), full.state_hash())
  assert_eq(merged.replayed_count, merged.events().length())
  assert_eq(merged.replayed_clock, 5)
  profile_reset()
}

///|
test "fork-shaped merge falls back to full rebuild with identical stateHash" {
  // clock 重叠的 fork 交错形态：新增事件插在既有同 clock 段中间，
  // 增量 apply 无法保持 replay 序 → 语义刚性回退全量路径。
  let a = unwrap_box(create_box("b2-fork", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let b = unwrap_box(create_box("b2-fork", agent_id="agent:executor"))
  for i in 1..<=3 {
    unwrap_event(b.put_fact("o\{i}", "po\{i}", "vo\{i}"))
  }
  profile_reset()
  profile_gate.val = true
  let (merged, report) = unwrap_merge_to(merge_to_box_with_report(a, b))
  profile_gate.val = false
  assert_eq(report.added, 3)
  assert_eq(stages_calls("rebuild"), 1)
  // 等价性兜底：与全集全量 import 对照逐字节一致
  let lines : Array[String] = []
  for e in a.events() {
    lines.push(event_json(e))
  }
  for e in b.events() {
    lines.push(event_json(e))
  }
  let full = unwrap_box(
    import_events_jsonl(lines.join("\n"), "b2-fork", agent_id="agent:planner"),
  )
  assert_eq(merged.state_hash(), full.state_hash())
  profile_reset()
}

///|
test "idempotent merge (added=0) skips rebuild entirely" {
  let a = unwrap_box(create_box("b2-idem", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let b = unwrap_box(import_box(a.snapshot(), "agent:planner"))
  profile_reset()
  profile_gate.val = true
  let (merged, report) = unwrap_merge_to(merge_to_box_with_report(a, b))
  profile_gate.val = false
  assert_eq(report.added, 0)
  assert_eq(report.duplicates, 3)
  assert_eq(stages_calls("rebuild"), 0)
  // 状态不变：hash 与事件数原样
  assert_eq(report.state_hash, merged.state_hash())
  assert_eq(merged.events().length(), 3)
  profile_reset()
}

///|
test "deep-copy derived state completeness merges equivalently" {
  // a 盒构造全类型派生状态（facts / decision / observation / artifact /
  // policy / action / vector）——deep 拷贝遗漏任一字段都会在此暴露。
  let a = unwrap_box(create_box("b2-deep", agent_id="agent:planner"))
  unwrap_event(a.put_fact("f1", "p1", "v1"))
  unwrap_event(a.put_fact("f2", "p2", "v2"))
  unwrap_event(a.add_decision("q1", "c1", "r1"))
  unwrap_event(a.add_observation("tool", "ok", "obs summary"))
  unwrap_event(a.add_artifact("art", "uri://x", "hash123"))
  unwrap_event(a.set_policy("next", "only_blocked", true))
  unwrap_event(a.add_action("act1", "do it", "P1"))
  unwrap_event(a.set_vector("vec1", [1.0, 2.0, 3.0]))
  // b = a 快照 + 2 条追加（clock 9/10 > a.max 8）——delta 形态
  let b = unwrap_box(import_box(a.snapshot(), "agent:planner"))
  unwrap_event(b.put_fact("d1", "pd", "vd1"))
  unwrap_event(b.put_fact("d2", "pd", "vd2"))
  // 全量对照盒：同事件序列从头 replay
  let full = unwrap_box(create_box("b2-deep", agent_id="agent:planner"))
  unwrap_event(full.put_fact("f1", "p1", "v1"))
  unwrap_event(full.put_fact("f2", "p2", "v2"))
  unwrap_event(full.add_decision("q1", "c1", "r1"))
  unwrap_event(full.add_observation("tool", "ok", "obs summary"))
  unwrap_event(full.add_artifact("art", "uri://x", "hash123"))
  unwrap_event(full.set_policy("next", "only_blocked", true))
  unwrap_event(full.add_action("act1", "do it", "P1"))
  unwrap_event(full.set_vector("vec1", [1.0, 2.0, 3.0]))
  unwrap_event(full.put_fact("d1", "pd", "vd1"))
  unwrap_event(full.put_fact("d2", "pd", "vd2"))
  profile_reset()
  profile_gate.val = true
  let (merged, report) = unwrap_merge_to(merge_to_box_with_report(a, b))
  profile_gate.val = false
  assert_eq(report.added, 2)
  assert_eq(report.duplicates, 8)
  assert_eq(stages_calls("rebuild"), 0)
  // 深拷贝字段完备性：各状态计数与源盒一致（+ 新增 fact）
  assert_eq(merged.decisions.length(), a.decisions.length())
  assert_eq(merged.observations.length(), a.observations.length())
  assert_eq(merged.artifacts.length(), a.artifacts.length())
  assert_eq(merged.policies.length(), a.policies.length())
  assert_eq(merged.actions.length(), a.actions.length())
  assert_eq(merged.vectors.length(), a.vectors.length())
  assert_eq(merged.facts.length(), a.facts.length() + 2)
  // 等价性硬契约：hash 与全量路径逐字节一致
  assert_eq(merged.state_hash(), full.state_hash())
  profile_reset()
}

///|
/// 回归锁（timeline 失序缺陷）：原地 merge_into_box（bridge merge op 路径）
/// 曾因后缀资格判定在 push 后求值而恒真，clock 重叠的 fork 合并误走增量
/// 路径、向 event_index_cache 有序数组尾部乱序 push → timeline 非 Lamport 序。
test "in-place fork merge keeps timeline clock-sorted" {
  let a = unwrap_box(create_box("b2-tl", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let b = unwrap_box(create_box("b2-tl", agent_id="agent:executor"))
  for i in 1..<=3 {
    unwrap_event(b.put_fact("o\{i}", "po\{i}", "vo\{i}"))
  }
  match merge_into_box(a, b) {
    Ok(_) => ()
    Err(err) => abort("merge_into_box failed: \{err.code()}")
  }
  let clocks = a.timeline().map(fn(e) { e.clock })
  // planner < executor 字典序：同 clock 段内 planner 先 apply
  assert_eq(clocks, [1, 1, 2, 2, 3, 3])
}
