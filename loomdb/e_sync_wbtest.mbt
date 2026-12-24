// ── E3 冲突日志增量维护等价性（白盒）：conflict_log_track 增量推进与全扫逐条对照
// ── 关键分歧场景：merge_strategies 终态判定（策略设置晚于同 field 多值写入时，
// ── 增量路径的判定读终态，与全扫语义一致）。

///|
/// 强制冲突缓存失效（模拟 rebuild 系路径清空）后的全扫对照
fn force_conflict_cache_miss(box : Box) -> Array[ConflictEntry] {
  box.conflict_log_cache = None
  box.conflict_log()
}

///|
test "conflict log incremental tracking matches full rebuild" {
  let box = unwrap_box(create_box("e3-incr", agent_id="agent:a"))
  // 序列 1：fact 覆盖（冲突 1）
  unwrap_event(box.put_fact("s1", "p", "v1"))
  unwrap_event(box.put_fact("s1", "p", "v2"))
  let snapshot1 = box.conflict_log()
  assert_eq(snapshot1.length(), 1)
  // 序列 2：field 多值（冲突 2）——先写多值，策略后设（终态判定场景）
  unwrap_event(box.set_task("e3-incr", "status", "open"))
  unwrap_event(box.set_task("e3-incr", "status", "blocked"))
  let snapshot2 = box.conflict_log()
  assert_eq(snapshot2.length(), 2)
  // 序列 3：策略晚设为 counter——全扫终态判定下该 field 历史冲突被抹除，
  // 增量维护必须与全扫一致（否则缓存脏）
  unwrap_event(box.set_merge_strategy("status", "counter"))
  let snapshot3 = box.conflict_log()
  assert_eq(snapshot3.length(), 1)
  // 全扫对照：逐条逐字段一致
  let full = force_conflict_cache_miss(box)
  assert_eq(full.length(), snapshot3.length())
  for index in 0..<full.length() {
    assert_eq(full[index].kind, snapshot3[index].kind)
    assert_eq(full[index].key, snapshot3[index].key)
    assert_eq(full[index].old_value, snapshot3[index].old_value)
    assert_eq(full[index].new_value, snapshot3[index].new_value)
    assert_eq(full[index].new_event_id, snapshot3[index].new_event_id)
  }
  // 序列 4：counter 字段继续累加（不产生冲突）+ retract（fact 冲突 2）
  unwrap_event(box.set_task("e3-incr", "status", "blocked"))
  let snapshot4 = box.conflict_log()
  assert_eq(snapshot4.length(), 1)
  unwrap_event(box.retract_fact("s1", "p"))
  let snapshot5 = box.conflict_log()
  assert_eq(snapshot5.length(), 2)
  // 全扫终对照
  let full_final = force_conflict_cache_miss(box)
  assert_eq(full_final.length(), snapshot5.length())
  assert_eq(
    full_final[full_final.length() - 1].kind,
    snapshot5[snapshot5.length() - 1].kind,
  )
}

///|
test "conflict log via merge incremental path matches full rebuild" {
  // merge_events 增量路径（B2 后缀形态）的批量 track 对照——用
  // merge_into_box 变异语义驱动（主盒缓存已填 → track 生效，bridge merge
  // op 的真实消费形态）：incoming 含「多值写入 + 晚设策略」——终态判定
  // 抹除历史冲突。
  let a = unwrap_box(create_box("e3-merge", agent_id="agent:a"))
  unwrap_event(a.put_fact("s", "p", "base"))
  let b = unwrap_box(create_box("e3-merge", agent_id="agent:b"))
  unwrap_event(b.put_fact("s", "p", "v1"))
  unwrap_event(b.put_fact("s", "p", "v2"))
  unwrap_event(b.set_task("e3-merge", "status", "x"))
  unwrap_event(b.set_task("e3-merge", "status", "y"))
  unwrap_event(b.set_merge_strategy("status", "counter"))
  // 先读一次填缓存（增量 track 生效前提）
  let _ = a.conflict_log()
  assert_true(a.conflict_log_cache is Some(_))
  let report = match merge_into_box(a, b) {
    Ok(value) => value
    Err(err) => abort("merge_into_box failed: \{err.code()}")
  }
  // merge 后 conflict_log（缓存命中 = 增量 track 结果）与全扫对照
  let via_merge = report.conflicts
  let cached = a.conflict_log()
  assert_eq(cached.length(), via_merge.length())
  // 强制全扫对照
  let full = force_conflict_cache_miss(a)
  assert_eq(full.length(), cached.length())
  for index in 0..<full.length() {
    assert_eq(full[index].kind, cached[index].kind)
    assert_eq(full[index].new_event_id, cached[index].new_event_id)
  }
}

///|
test "conflict log cache survives reads and resets on invalidate" {
  let box = unwrap_box(create_box("e3-cache", agent_id="agent:a"))
  unwrap_event(box.put_fact("s", "p", "v1"))
  unwrap_event(box.put_fact("s", "p", "v2"))
  let first = box.conflict_log()
  assert_true(box.conflict_log_cache is Some(_))
  // 读命中：同一引用（O(1)）
  let second = box.conflict_log()
  assert_eq(second.length(), first.length())
  // 写（append 系）增量推进不清缓存
  unwrap_event(box.put_fact("s", "p", "v3"))
  assert_true(box.conflict_log_cache is Some(_))
  // rebuild 系（compact）清缓存
  let _ = match box.compact() {
    Ok(_) => ()
    Err(err) => abort("compact failed: \{err.code()}")
  }
  assert_true(box.conflict_log_cache is None)
}
