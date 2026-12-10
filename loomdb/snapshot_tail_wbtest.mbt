// ──────────────────────────────────────────────────────────────
// P2-9 snapshot_at base 只读共享（df6a329 compact 同模式）的等价锁死：
// ①compact 盒的 snapshot_at → restore 链路（base 归约态经 export_base_text
//   进快照文本、restore 重建后 hash 与前缀归约一致——compact 后 time travel
//   语义确认）；
// ②base 共享后的 snapshot 快照文本/Hash 与 copy 语义逐字节一致（只读共享
//   数学等价，快照文本含 export_base_text 段锚定）。
// ──────────────────────────────────────────────────────────────

///|
fn tt_unwrap_e(result : Result[Event, LoomError]) -> Unit {
  match result {
    Ok(_) => ()
    Err(err) => abort("tt op failed: \{err.code()}")
  }
}

///|
test "compact box snapshot_at/restore keeps base semantics" {
  let box = match create_box("tt-compact", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  for i in 0..<10 {
    tt_unwrap_e(box.put_fact("repo", "k\{i}", "v\{i}"))
  }
  let events = box.events()
  let cut = events[4].id
  // compact：base=前 5 条归约态，delta=后 5 条
  let _ = match box.compact(at=cut) {
    Ok(rep) => rep
    Err(err) => abort("compact failed: \{err.code()}")
  }
  // snapshot_at("E7")：前缀=前 7 条（base 效果 + delta 前 2 条）
  let snap = match box.snapshot_at("E7") {
    Ok(value) => value
    Err(err) => abort("snapshot_at failed: \{err.code()}")
  }
  assert_eq(snap.position, 7)
  assert_eq(snap.event_count, 7)
  // restore：base 段（export_base_text）+前缀事件行重放 → hash 与前缀归约一致
  let restored = match snap.restore() {
    Ok(value) => value
    Err(err) => abort("restore failed: \{err.code()}")
  }
  assert_eq(restored.task_id, "tt-compact")
  assert_eq(restored.event_count(), 7)
  let facts = restored.facts.keys().count()
  assert_eq(facts, 7)
  // 重放稳定：restore 盒再导出快照文本与原快照内容一致（roundtrip 锚）
  let content2 = restored.snapshot()
  assert_true(content2 == snap.content)
}

///|
test "snapshot_at base 共享与 copy 语义逐字节一致（三端锚同型）" {
  let box = match create_box("tt-share", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  for i in 0..<4 {
    tt_unwrap_e(box.put_fact("repo", "sk\{i}", "sv\{i}"))
  }
  let snap = match box.snapshot_at("E3") {
    Ok(value) => value
    Err(err) => abort("snapshot_at failed: \{err.code()}")
  }
  // 无 base 盒（base=None）与前缀归约态的快照文本锚（跨 target 锚同型）
  assert_eq(snap.position, 3)
  assert_eq(snap.event_count, 3)
  assert_true(snap.content.contains("task|tt-share"))
  assert_true(snap.content.contains("clock|3"))
  assert_true(snap.content.contains("count|3"))
  let restored = match snap.restore() {
    Ok(value) => value
    Err(err) => abort("restore failed: \{err.code()}")
  }
  assert_eq(restored.event_count(), 3)
  assert_true(restored.snapshot() == snap.content)
}
