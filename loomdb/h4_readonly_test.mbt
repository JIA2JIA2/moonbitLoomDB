// ──────────────────────────────────────────────────────────────
// H4 只读副本（轨道 H 并发多进程）：盒级只读标志拒绝所有用户写路径，
// 但内部再同步路径（apply_events_incremental）仍可把源端事件重放进副本。
// 只读标志为旁路归约态，不进 canonical、不进 stateHash。
// ──────────────────────────────────────────────────────────────

///|
// H4：设置只读标志后，所有用户写路径（put_fact/set_task/retract）被拒绝。
test "H4 read_only flag rejects all user writes" {
  let box = expect(@loomdb.create_box("h4-ro", agent_id="agent:writer"))
  let _ = expect(box.put_fact("s", "p", "v1"))
  assert_false(box.is_read_only())
  // 切到只读副本。
  box.set_read_only(true)
  assert_true(box.is_read_only())
  // 写路径全部被拒。
  assert_eq(
    box.put_fact("s2", "p", "v2").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
  assert_eq(
    box.set_task("h4-ro", "status", "blocked").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
  assert_eq(
    box.retract_fact("s", "p").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
}

///|
// H4：只读副本清除标志后恢复可写。
test "H4 clearing read_only restores writability" {
  let box = expect(@loomdb.create_box("h4-rw", agent_id="agent:writer"))
  box.set_read_only(true)
  assert_eq(
    box.put_fact("s", "p", "v1").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
  box.set_read_only(false)
  assert_false(box.is_read_only())
  let _ = expect(box.put_fact("s", "p", "v1"))
}

///|
// H4：只读标志不进 stateHash——设置/清除前后归约态不变。
test "H4 read_only flag does not affect stateHash" {
  let box = expect(@loomdb.create_box("h4-hash", agent_id="agent:writer"))
  let _ = expect(box.put_fact("s", "p", "v1"))
  let before = box.state_hash()
  box.set_read_only(true)
  assert_eq(box.state_hash(), before)
  box.set_read_only(false)
  assert_eq(box.state_hash(), before)
}

///|
// H4：只读副本可通过内部再同步路径（apply_events_incremental）接收源端
// 新事件——用户写被拒，但运维重放不受影响。
test "H4 read_only replica accepts incremental resync events" {
  // 源盒：可写，产生新事件。
  let source = expect(@loomdb.create_box("h4-src", agent_id="agent:src"))
  let _ = expect(source.put_fact("s", "p", "v1"))
  // 副本：fork 自源盒，切只读。
  let replica = expect(source.fork("h4-replica", agent_id="agent:replica"))
  replica.set_read_only(true)
  // 源端再写新事件。
  let _ = expect(source.put_fact("s2", "p", "v2"))
  // 副本用户写被拒。
  assert_eq(
    replica.put_fact("s3", "p", "v3").unwrap_err().code(),
    "E_PERMISSION_DENIED",
  )
  // 副本通过增量再同步接收源端新事件（apply_events_incremental 不经 can_write）。
  let new_events : Array[@loomdb.Event] = []
  for event in source.events() {
    // 只取副本尚未有的事件（按 clock 判定）。
    if event.clock > replica.clock() {
      new_events.push(event)
    }
  }
  let _ = replica.apply_events_incremental(new_events)
  // 副本现在能查到源端的新事实。
  let ctx = expect(replica.context("agent:observer", "h4-replica"))
  let mut found = false
  for fact in ctx.facts {
    if fact.subject == "s2" && fact.object == "v2" {
      found = true
    }
  }
  assert_true(found)
}
