// delta_restore_test.mbt — 增量快照 / delta restore 完整测试集
//
// 方案 D 核心验证：
// 1. snapshot_since_clock_jsonl 从全量 events JSONL 过滤出 delta events
// 2. import checkpoint events → apply_events_incremental(delta) → state_hash == 全量 import

///|
fn make_fact_events(count : Int32) -> Array[@loomdb.Event] {
  let events : Array[@loomdb.Event] = []
  for i in 1..<=count {
    events.push({
      id: "agent:test#" + i.to_string(),
      author: "agent:test",
      clock: i,
      kind: @loomdb.FactSet(
        "repo",
        "k_" + i.to_string(),
        "v_" + i.to_string(),
        None,
        None,
        None,
        None,
      ),
      schema_version: 1,
    })
  }
  events
}

///|
fn events_to_jsonl(events : Array[@loomdb.Event]) -> String {
  let lines : Array[String] = []
  for e in events {
    lines.push(@loomdb.event_json(e))
  }
  lines.join("\n")
}

///|
test "D1: checkpoint import + incremental apply == full rebuild (same task_id)" {
  let all = make_fact_events(20)
  let all_jsonl = events_to_jsonl(all)

  let cp_events : Array[@loomdb.Event] = []
  let delta_events : Array[@loomdb.Event] = []
  for e in all {
    if e.clock <= 10 {
      cp_events.push(e)
    } else {
      delta_events.push(e)
    }
  }
  let cp_jsonl = events_to_jsonl(cp_events)

  // 路径 1: 全量 import rebuild
  let b1 = expect(
    @loomdb.import_events_jsonl(all_jsonl, "d1-test", agent_id="agent:test"),
  )

  // 路径 2: checkpoint rebuild + incremental apply（同 task_id）
  let b2 = expect(
    @loomdb.import_events_jsonl(cp_jsonl, "d1-test", agent_id="agent:test"),
  )
  let _ = b2.apply_events_incremental(delta_events)

  assert_eq(b1.state_hash(), b2.state_hash())
  assert_eq(b1.clock, b2.clock)
  assert_eq(b1.event_count(), b2.event_count())
}

///|
test "D2: snapshot_since_clock_jsonl filters delta events correctly" {
  let all = make_fact_events(15)
  let all_jsonl = events_to_jsonl(all)

  let since : Int32 = 10
  let delta_jsonl = @loomdb.snapshot_since_clock_jsonl(all_jsonl, Some(since))
  let delta = expect(@loomdb.decode_events_jsonl(delta_jsonl))

  assert_eq(delta.length(), 5)
  for e in delta {
    assert_eq(e.clock > 10, true)
  }
}

///|
test "D3: incremental apply preserves checkpoint facts" {
  let all = make_fact_events(10)

  let cp_events : Array[@loomdb.Event] = []
  let delta_events : Array[@loomdb.Event] = []
  for e in all {
    if e.clock <= 5 {
      cp_events.push(e)
    } else {
      delta_events.push(e)
    }
  }
  let cp_jsonl = events_to_jsonl(cp_events)

  let box = expect(
    @loomdb.import_events_jsonl(cp_jsonl, "d3", agent_id="agent:test"),
  )
  assert_eq(box.clock, 5)
  let _ = box.apply_events_incremental(delta_events)
  assert_eq(box.clock, 10)
  assert_eq(box.event_count(), 10)
}

///|
test "D4: empty delta → state_hash unchanged" {
  let all = make_fact_events(5)
  let all_jsonl = events_to_jsonl(all)

  let box = expect(
    @loomdb.import_events_jsonl(all_jsonl, "d4", agent_id="agent:test"),
  )
  let hash_before = box.state_hash()
  let delta : Array[@loomdb.Event] = []
  let _ = box.apply_events_incremental(delta)
  assert_eq(box.state_hash(), hash_before)
}
