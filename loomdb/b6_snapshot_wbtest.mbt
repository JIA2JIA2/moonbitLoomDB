// ──────────────────────────────────────────────────────────────
// B6 snapshot_at 快路径验证：at 对齐当前末位（prefix == 全部事件）时，
// prefix 状态 == 主盒状态——快照直接从主盒构造（零重放零拷贝）。
// 历史中点时点的前缀状态提取仍需重放（LWW 覆盖不可逆，语义必需）。
// 两条路径的快照逐字节对照（content/state_hash/position/event_count）；
// 快路径命中以 profile rebuild 计数锁死（末位 0 次 vs 中点 ≥1 次）。
// ──────────────────────────────────────────────────────────────

///|
/// snapshot_at 解包辅助
fn unwrap_snap(result : Result[BoxSnapshot, LoomError]) -> BoxSnapshot {
  match result {
    Ok(snap) => snap
    Err(err) => abort("snapshot_at failed: \{err.code()}")
  }
}

///|
/// 复刻 B6 前的 prefix_box 路径（对照基准——独立于被测实现）
fn snapshot_at_via_prefix_box(a : Box, at : String) -> BoxSnapshot {
  let (ordered, _, dropped) = a.build_event_index()
  let prefix : Array[Event] = []
  let mut event_id = ""
  let mut position = 0
  match parse_snapshot_at(at) {
    Some(index) => {
      let count = index - dropped
      for offset in 0..<count {
        prefix.push(ordered[offset])
      }
      position = index
      event_id = ordered[count - 1].id
    }
    None => {
      for event in ordered {
        prefix.push(event)
        position = position + 1
        if event.id == at {
          event_id = event.id
          break
        }
      }
      position = dropped + position
    }
  }
  let prefix_box = new_box(a.task_id, a.agent_id)
  prefix_box.template = a.template
  prefix_box.slots = a.slots.copy()
  prefix_box.base = match a.base {
    Some(base) => Some(base)
    None => None
  }
  prefix_box.now = a.now
  prefix_box.events = prefix
  prefix_box.clock = prefix[prefix.length() - 1].clock
  prefix_box.rebuild()
  snapshot_from_box(prefix_box, event_id, position)
}

///|
test "snapshot_at current-position hits fast path with byte-identical snapshot" {
  let a = unwrap_box(create_box("b6-snap", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  // 快路径：末位时点（E10 = dropped(0) + ordered.length(10)）
  profile_reset()
  profile_gate.val = true
  let fast = unwrap_snap(a.snapshot_at("E10"))
  profile_gate.val = false
  assert_eq(stages_calls("rebuild"), 0)
  // 对照基准：prefix_box 全量重放路径
  let baseline = snapshot_at_via_prefix_box(a, "E10")
  // 逐字节对照
  assert_eq(fast.at, baseline.at)
  assert_eq(fast.position, baseline.position)
  assert_eq(fast.event_count, baseline.event_count)
  assert_eq(fast.state_hash, baseline.state_hash)
  assert_eq(fast.content, baseline.content)
  profile_reset()
}

///|
test "snapshot_at mid-point still replays with byte-identical snapshot" {
  let a = unwrap_box(create_box("b6-mid", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  profile_reset()
  profile_gate.val = true
  let mid = unwrap_snap(a.snapshot_at("E5"))
  profile_gate.val = false
  // 前缀状态提取语义必需重放（LWW 覆盖不可逆）
  assert_true(stages_calls("rebuild") >= 1)
  let baseline = snapshot_at_via_prefix_box(a, "E5")
  assert_eq(mid.position, baseline.position)
  assert_eq(mid.state_hash, baseline.state_hash)
  assert_eq(mid.content, baseline.content)
  profile_reset()
}

///|
test "fast-path snapshot restores round-trip with integrity" {
  let a = unwrap_box(create_box("b6-restore", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let fast = unwrap_snap(a.snapshot_at("E10"))
  let restored = unwrap_box(fast.restore(agent_id="agent:planner"))
  // restore 内置校验（task_id/event_count/state_hash）通过即往返一致
  assert_eq(restored.state_hash(), a.state_hash())
  assert_eq(restored.events().length(), a.events().length())
}

// ── B6 asOf 重放游标：序列/重复查询免全量重放 ─────────────────────

///|
test "snapshot_at sequential positions extend cursor without full replay" {
  let a = unwrap_box(create_box("b6-seq", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  // 首查（E3）：无游标 → 全量重放 1 次
  profile_reset()
  profile_gate.val = true
  let s3 = unwrap_snap(a.snapshot_at("E3"))
  assert_true(stages_calls("rebuild") >= 1)
  profile_gate.val = false
  // 续放段单独计数（隔离首查的全量重放）：E6/E9 应零 rebuild
  profile_reset()
  profile_gate.val = true
  let s6 = unwrap_snap(a.snapshot_at("E6"))
  let s9 = unwrap_snap(a.snapshot_at("E9"))
  assert_eq(stages_calls("rebuild"), 0)
  profile_gate.val = false
  // 各点与独立 prefix_box 基准逐字节对照（续放 ≡ 全量 replay）
  let b3 = snapshot_at_via_prefix_box(a, "E3")
  let b6 = snapshot_at_via_prefix_box(a, "E6")
  let b9 = snapshot_at_via_prefix_box(a, "E9")
  assert_eq(s3.state_hash, b3.state_hash)
  assert_eq(s3.content, b3.content)
  assert_eq(s6.state_hash, b6.state_hash)
  assert_eq(s6.content, b6.content)
  assert_eq(s9.state_hash, b9.state_hash)
  assert_eq(s9.content, b9.content)
  profile_reset()
}

///|
test "snapshot_at repeated position hits cursor with zero replay" {
  let a = unwrap_box(create_box("b6-repeat", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let first = unwrap_snap(a.snapshot_at("E5"))
  profile_reset()
  profile_gate.val = true
  let second = unwrap_snap(a.snapshot_at("E5"))
  // 游标同时点命中：零重放
  assert_eq(stages_calls("rebuild"), 0)
  profile_gate.val = false
  assert_eq(first.state_hash, second.state_hash)
  assert_eq(first.content, second.content)
  profile_reset()
}

///|
test "snapshot_at backward position falls back to full replay" {
  let a = unwrap_box(create_box("b6-back", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let _ = unwrap_snap(a.snapshot_at("E8"))
  profile_reset()
  profile_gate.val = true
  let back = unwrap_snap(a.snapshot_at("E3"))
  // 倒退不可续放（LWW 覆盖不可逆）→ 全量重建
  assert_true(stages_calls("rebuild") >= 1)
  profile_gate.val = false
  let baseline = snapshot_at_via_prefix_box(a, "E3")
  assert_eq(back.state_hash, baseline.state_hash)
  assert_eq(back.content, baseline.content)
  profile_reset()
}

///|
test "asof cursor invalidated by append and rebuilt consistently" {
  let a = unwrap_box(create_box("b6-inval", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let _ = unwrap_snap(a.snapshot_at("E5"))
  // 写路径失效游标（append → incremental_update_caches）
  unwrap_event(a.put_fact("late", "key", "v"))
  profile_reset()
  profile_gate.val = true
  let s6 = unwrap_snap(a.snapshot_at("E6"))
  // 游标已失效 → 全量重放
  assert_true(stages_calls("rebuild") >= 1)
  profile_gate.val = false
  let baseline = snapshot_at_via_prefix_box(a, "E6")
  assert_eq(s6.state_hash, baseline.state_hash)
  assert_eq(s6.content, baseline.content)
  profile_reset()
}

///|
test "asof cursor replay is equivalent with same-clock cross-author events" {
  let a = unwrap_box(create_box("b6-clock", agent_id="agent:planner"))
  // 手工构造跨 author 同 clock 事件流（clock 3 有 agent:a/agent:b 两条）：
  // apply_events_incremental 的 clock > baseline 守卫会拒绝同 clock 续放，
  // 游标续放直接 apply_one_event，序由 compare_event 次键保证。
  let events : Array[Event] = []
  for i in 1..<=2 {
    events.push({
      id: "agent:a#\{i}",
      author: "agent:a",
      clock: i,
      kind: FactSet("s", "p\{i}", "va\{i}", None, None, None, None),
      schema_version: 1,
    })
  }
  events.push({
    id: "agent:a#3",
    author: "agent:a",
    clock: 3,
    kind: FactSet("s", "p3", "same-clock-a", None, None, None, None),
    schema_version: 1,
  })
  events.push({
    id: "agent:b#3",
    author: "agent:b",
    clock: 3,
    kind: FactSet("s", "p4", "same-clock-b", None, None, None, None),
    schema_version: 1,
  })
  events.push({
    id: "agent:a#4",
    author: "agent:a",
    clock: 4,
    kind: FactSet("s", "p5", "after", None, None, None, None),
    schema_version: 1,
  })
  let box = unwrap_box(a.replay(events))
  // 顺序查询跨同 clock 边界（E3 → E4 续放段首事件 clock == 前缀末 clock）
  let s3 = unwrap_snap(box.snapshot_at("E3"))
  let s4 = unwrap_snap(box.snapshot_at("E4"))
  let s5 = unwrap_snap(box.snapshot_at("E5"))
  let b4 = snapshot_at_via_prefix_box(box, "E4")
  let b5 = snapshot_at_via_prefix_box(box, "E5")
  assert_eq(s4.position, 4)
  assert_eq(s4.state_hash, b4.state_hash)
  assert_eq(s4.content, b4.content)
  assert_eq(s5.state_hash, b5.state_hash)
  assert_eq(s5.content, b5.content)
  assert_eq(s3.position, 3)
}

///|
test "asof cursor works on compacted box with base" {
  let a = unwrap_box(create_box("b6-base", agent_id="agent:planner"))
  for i in 1..<=10 {
    unwrap_event(a.put_fact("s\{i}", "p\{i}", "v\{i}"))
  }
  let _ = match a.compact(at="E4") {
    Ok(rep) => rep
    Err(err) => abort("compact failed: \{err.code()}")
  }
  // compact 走 rebuild → 游标清空；E7 首查全量构造（base copy），E9 续放
  let s7 = unwrap_snap(a.snapshot_at("E7"))
  let s9 = unwrap_snap(a.snapshot_at("E9"))
  let b7 = snapshot_at_via_prefix_box(a, "E7")
  let b9 = snapshot_at_via_prefix_box(a, "E9")
  assert_eq(s7.state_hash, b7.state_hash)
  assert_eq(s7.content, b7.content)
  assert_eq(s9.state_hash, b9.state_hash)
  assert_eq(s9.content, b9.content)
}
