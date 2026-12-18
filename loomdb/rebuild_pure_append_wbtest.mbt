// ──────────────────────────────────────────────────────────────
// B1 rebuild 纯追加快速路径验证：apply_delta_events 批量场景。
//
// 命中条件（box.mbt rebuild_inner §2.5）：尾段 k=count-replayed_count 个
// 事件全部 clock > append_base_clock（进入批量前的基线 = 前缀最大 clock）
// 且 replayed_clock == max_clock（尾段已逐个 apply_one_event）→ 仅排尾段
// O(k log k)，前缀零拷贝零移动，不重放任何事件。
//
// 路径命中以 profile_hit 计数锁死（rebuild.fast_tail / rebuild.full /
// rebuild.incremental，gate 显式开、测后复位）；派生状态与 stateHash 以
// 「同事件集全量 import 对照盒」兜底等价——两条路径结果必须逐字节一致。
// ──────────────────────────────────────────────────────────────

///|
/// profile_stages 中某 stage 的累计调用数（同包白盒直读；未记录 → 0）
fn stages_calls(name : String) -> Int32 {
  match profile_stages.val.get(name) {
    Some(st) => st.calls
    None => 0
  }
}

///|
test "apply_delta_events pure-append hits fast tail path (O(k))" {
  // 基线盒 3 条（clock 1-3），快照 import 后 replayed_* 自洽
  let base = unwrap_box(create_box("pure-app", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(base.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let restored = unwrap_box(import_box(base.snapshot(), "agent:planner"))
  assert_eq(restored.replayed_count, restored.events().length())
  assert_eq(restored.replayed_clock, 3)
  // delta：源盒同 task 同序列多垫 2 条（clock 4/5，严格 > 基线 3）
  let source = unwrap_box(create_box("pure-app", agent_id="agent:planner"))
  for i in 1..<=5 {
    unwrap_event(source.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let delta : Array[Event] = []
  for e in source.events() {
    if e.clock > 3 {
      delta.push(e)
    }
  }
  assert_eq(delta.length(), 2)
  // 路径锁死：快速分支恰命中一次，全量/增量分支未走
  profile_reset()
  profile_gate.val = true
  let applied = restored.apply_delta_events(delta)
  profile_gate.val = false
  assert_eq(applied, 2)
  assert_eq(stages_calls("rebuild.fast_tail"), 1)
  assert_eq(stages_calls("rebuild.full"), 0)
  assert_eq(stages_calls("rebuild.incremental"), 0)
  // 收尾正确：三件套同步、hash 与源盒全量路径一致（等价性兜底）
  assert_eq(restored.replayed_count, restored.events().length())
  assert_eq(restored.replayed_clock, 5)
  assert_eq(restored.state_hash(), source.state_hash())
  // 分配时钟已推进：后续 append 不与 delta 事件撞 clock 撞 id
  unwrap_event(restored.put_fact("s6", "p6", "v6"))
  let evs = restored.events()
  assert_eq(evs.length(), 6)
  assert_eq(evs[evs.length() - 1].clock, 6)
  profile_reset()
}

///|
test "back-dated delta falls back to full rebuild with identical hash" {
  let base = unwrap_box(create_box("bd-app", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(base.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let restored = unwrap_box(import_box(base.snapshot(), "agent:planner"))
  // delta 混入 back-dated：clock=2 <= 基线 3（另一 author 合法并发）
  let other = unwrap_box(create_box("bd-other", agent_id="agent:executor"))
  unwrap_event(other.put_fact("o1", "po", "ov1")) // executor clock=1
  unwrap_event(other.put_fact("o2", "po", "ov2")) // executor clock=2
  let delta : Array[Event] = []
  for e in other.events() {
    if e.clock == 2 {
      delta.push(e)
    }
  }
  // 再加一条正常新增（clock 4 > 基线）
  let source = unwrap_box(create_box("bd-app", agent_id="agent:planner"))
  for i in 1..<=4 {
    unwrap_event(source.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  for e in source.events() {
    if e.clock == 4 {
      delta.push(e)
    }
  }
  assert_eq(delta.length(), 2)
  // 快速分支被 back-dated 拒绝 → 全量重放
  profile_reset()
  profile_gate.val = true
  let applied = restored.apply_delta_events(delta)
  profile_gate.val = false
  assert_eq(applied, 2)
  assert_eq(stages_calls("rebuild.full"), 1)
  assert_eq(stages_calls("rebuild.fast_tail"), 0)
  // 等价性兜底：与同事件集全量 import 对照盒 hash 逐字节一致
  let all : Array[Event] = []
  for e in restored_before_delta_events(base) {
    all.push(e)
  }
  for e in delta {
    all.push(e)
  }
  let lines : Array[String] = []
  for e in all {
    lines.push(event_json(e))
  }
  let full = unwrap_box(
    import_events_jsonl(lines.join("\n"), "bd-app", agent_id="agent:planner"),
  )
  assert_eq(restored.state_hash(), full.state_hash())
  assert_eq(restored.replayed_count, restored.events().length())
  profile_reset()
}

///|
test "same-clock concurrent delta falls back (conservative correctness)" {
  // P1 修正呼应：delta 契约「clock > 基线」在同 clock 并发下不成立——
  // clock == 基线的事件可能插入前缀同 clock 段中间，快速分支保守拒绝。
  let base = unwrap_box(create_box("sc-app", agent_id="agent:planner"))
  for i in 1..<=3 {
    unwrap_event(base.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let restored = unwrap_box(import_box(base.snapshot(), "agent:planner"))
  // 并发 author 的 clock=3（== 基线）+ 正常新增 clock=4
  let other = unwrap_box(create_box("sc-other", agent_id="agent:executor"))
  unwrap_event(other.put_fact("o1", "po", "ov1")) // executor clock=1
  unwrap_event(other.put_fact("o2", "po", "ov2")) // executor clock=2
  unwrap_event(other.put_fact("o3", "po", "ov3")) // executor clock=3
  let delta : Array[Event] = []
  for e in other.events() {
    if e.clock == 3 {
      delta.push(e)
    }
  }
  let source = unwrap_box(create_box("sc-app", agent_id="agent:planner"))
  for i in 1..<=4 {
    unwrap_event(source.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  for e in source.events() {
    if e.clock == 4 {
      delta.push(e)
    }
  }
  assert_eq(delta.length(), 2)
  profile_reset()
  profile_gate.val = true
  let applied = restored.apply_delta_events(delta)
  profile_gate.val = false
  assert_eq(applied, 2)
  assert_eq(stages_calls("rebuild.full"), 1)
  assert_eq(stages_calls("rebuild.fast_tail"), 0)
  // 等价性兜底：全量 import 对照
  let all : Array[Event] = []
  for e in restored_before_delta_events(base) {
    all.push(e)
  }
  for e in delta {
    all.push(e)
  }
  let lines : Array[String] = []
  for e in all {
    lines.push(event_json(e))
  }
  let full = unwrap_box(
    import_events_jsonl(lines.join("\n"), "sc-app", agent_id="agent:planner"),
  )
  assert_eq(restored.state_hash(), full.state_hash())
  assert_eq(restored.replayed_count, restored.events().length())
  profile_reset()
}

///|
/// 取盒内事件的深拷贝序列（对照构造用，避免引用共享改动）
fn restored_before_delta_events(source : Box) -> Array[Event] {
  let events : Array[Event] = []
  for e in source.events() {
    events.push(e)
  }
  events
}
