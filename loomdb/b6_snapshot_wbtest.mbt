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
