// ──────────────────────────────────────────────────────────────
// P0-a rebuild 快速路径验证：apply_events_incremental 补齐
// replayed_count 维护后，后续 rebuild 命中快速路径（免全量排序/replay）。
// wbtest 同包白盒：直接断言私有字段 replayed_clock / replayed_count，
// 并以派生状态等价性（增量 == 全量）兜底语义。
// ──────────────────────────────────────────────────────────────

///|
fn unwrap_box(result : Result[Box, LoomError]) -> Box {
  match result {
    Ok(box) => box
    Err(err) => abort("box op failed: \{err.code()}")
  }
}

///|
fn unwrap_ctx(result : Result[ContextPack, LoomError]) -> ContextPack {
  match result {
    Ok(pack) => pack
    Err(err) => abort("context failed: \{err.code()}")
  }
}

///|
fn unwrap_event(result : Result[Event, LoomError]) -> Unit {
  match result {
    Ok(_) => ()
    Err(err) => abort("event op failed: \{err.code()}")
  }
}

///|
/// 从源盒取 clock 严格大于 baseline 的真实事件（delta 形态）。
fn make_delta(source : Box, baseline : Int32) -> Array[Event] {
  let delta : Array[Event] = []
  for e in source.events() {
    if e.clock > baseline {
      delta.push(e)
    }
  }
  delta
}

///|
test "apply_events_incremental maintains replayed_count for fast path" {
  let box = unwrap_box(create_box("fastpath-box", agent_id="agent:planner"))
  unwrap_event(box.put_fact("s0", "p0", "v0"))
  unwrap_event(box.put_fact("s1", "p1", "v1"))
  unwrap_event(box.put_fact("s2", "p2", "v2"))
  // append 路径已维护两字段（apply_one_event box.mbt:1163）
  assert_eq(box.replayed_count, box.events().length())
  assert_eq(box.replayed_clock, box.clock)
  let baseline_count = box.events().length()
  let baseline_clock = box.clock
  // delta 来源：独立源盒垫 3 条后写 2 条（clock 4/5 > baseline 3）
  let source = unwrap_box(create_box("fastpath-src", agent_id="agent:planner"))
  for i in 0..<3 {
    unwrap_event(source.put_fact("pad\{i}", "pp", "pv"))
  }
  unwrap_event(source.put_fact("d1", "pd", "vd1"))
  unwrap_event(source.put_fact("d2", "pd", "vd2"))
  let delta = make_delta(source, baseline_clock)
  assert_eq(delta.length(), 2)
  let _ = box.apply_events_incremental(delta)
  // 修复点：增量后 replayed_count 必须等于事件总数，否则后续 rebuild
  // 不命中快速路径，restore_checkpoint 后每次读都要全量排序
  assert_eq(box.replayed_count, box.events().length())
  assert_eq(box.events().length(), baseline_count + 2)
  assert_eq(box.replayed_clock, box.clock)
  // rebuild 走快速路径后派生状态与 hash 不变（语义等价兜底；
  // FactState 无 Eq/Debug，facts 用长度 + hash 相等做等价断言）
  let hash_before = box.state_hash()
  let facts_before = unwrap_ctx(box.context("agent:planner", "fastpath-box")).facts.length()
  box.rebuild()
  assert_eq(box.state_hash(), hash_before)
  assert_eq(
    unwrap_ctx(box.context("agent:planner", "fastpath-box")).facts.length(),
    facts_before,
  )
  assert_eq(box.replayed_count, box.events().length())
}

///|
test "apply_events_incremental reversed input also maintains fast-path fields" {
  // 逆序输入（p0_incremental_equiv_test 同款形态）：baseline 为进入时
  // box.clock，非逐事件递增；修复的字段维护对两种形态都必须成立。
  let a = unwrap_box(create_box("fp-rev", agent_id="agent:a"))
  unwrap_event(a.put_fact("x", "px", "1"))
  unwrap_event(a.put_fact("y", "py", "2"))
  let b = unwrap_box(create_box("fp-rev", agent_id="agent:b"))
  unwrap_event(b.put_fact("z", "pz", "3"))
  let merged = unwrap_box(merge_to_box(a, b))
  let evs = merged.events()
  let rev : Array[Event] = []
  let mut i = evs.length() - 1
  while i >= 0 {
    rev.push(evs[i])
    i = i - 1
  }
  let inc = unwrap_box(create_box("fp-rev", agent_id="agent:a"))
  let _ = inc.apply_events_incremental(rev)
  assert_eq(inc.state_hash(), merged.state_hash())
  assert_eq(inc.replayed_count, inc.events().length())
  let mut max_clock : Int32 = 0
  for e in inc.events() {
    if e.clock > max_clock {
      max_clock = e.clock
    }
  }
  assert_eq(inc.replayed_clock, max_clock)
  // rebuild 后 hash 仍等价（快速路径不破坏收敛性）
  inc.rebuild()
  assert_eq(inc.state_hash(), merged.state_hash())
}


///|
test "LOOMDB1 clock header roundtrip and legacy snapshot compatibility" {
  // P0-c：export_text 带 clock| 头；import 兼容旧快照（无 clock 行）
  let box = unwrap_box(create_box("clock-hdr", agent_id="agent:planner"))
  unwrap_event(box.put_fact("s1", "p1", "v1"))
  unwrap_event(box.put_fact("s2", "p2", "v2"))
  let text = box.snapshot()
  let lines : Array[String] = []
  for sv in text.split("\n") {
    lines.push(sv.to_owned())
  }
  assert_eq(lines[0], "LOOMDB1")
  assert_eq(lines[1], "task|clock-hdr")
  assert_eq(lines[2], "clock|2")
  assert_eq(lines[3], "count|2") // P1 计数锚
  // 含 clock 头的快照往返
  let restored = unwrap_box(import_box(text, "agent:planner"))
  assert_eq(restored.state_hash(), box.state_hash())
  // 旧快照（无 clock 行）兼容：手工移除 clock 行后仍可导入
  let legacy_lines : Array[String] = []
  for line in lines {
    if line != "clock|2" && line != "count|2" {
      legacy_lines.push(line)
    }
  }
  let legacy = legacy_lines.join("\n")
  let restored_legacy = unwrap_box(import_box(legacy, "agent:planner"))
  assert_eq(restored_legacy.state_hash(), box.state_hash())
}

///|
test "apply_delta_events advances allocator clock (restore regression)" {
  // P2 修复回归：组合 data reload（import_box 快照段 + apply_delta_events
  // delta 段）后 self.clock 必须恢复到 max(事件 clock)。rebuild 只维护
  // replayed_clock、不推进分配时钟——缺失推进导致 reload 后新事件与已有
  // 事件撞 clock 撞 id（bridge 端 box.clock 停在快照头，restore 回归根因）。
  let base = unwrap_box(create_box("delta-clk", agent_id="agent:planner"))
  unwrap_event(base.put_fact("s1", "p1", "v1")) // clock=1
  let snap = base.snapshot()
  let restored = unwrap_box(import_box(snap, "agent:planner"))
  assert_eq(restored.clock, 1) // 头 clock 基线
  // delta：源盒（同名 task，canonical hash 含 task_id）与 base 对齐 1 条
  // 后追加 1 条（clock=2 > 快照头 clock=1）
  let source = unwrap_box(create_box("delta-clk", agent_id="agent:planner"))
  unwrap_event(source.put_fact("s1", "p1", "v1"))
  unwrap_event(source.put_fact("d1", "pd", "vd1")) // clock=2
  let delta = make_delta(source, 1)
  assert_eq(delta.length(), 1)
  let applied = restored.apply_delta_events(delta)
  assert_eq(applied, 1)
  // 修复点：分配时钟推进到 delta 事件 max clock
  assert_eq(restored.clock, 2)
  // 派生收敛：与源盒全量路径等价
  assert_eq(restored.state_hash(), source.state_hash())
  // 后续 append 不与已有事件撞 clock 撞 id（事故链第 3 步）
  unwrap_event(restored.put_fact("d2", "pd", "vd2"))
  let evs = restored.events()
  assert_eq(evs.length(), 3)
  let last = evs[evs.length() - 1]
  assert_eq(last.clock, 3)
  assert_eq(last.id, "agent:planner#3")
}
