// ──────────────────────────────────────────────────────────────
// P2-13 向量持久化 roundtrip 锁死：set_vector（VectorSet 事件）→
// events.jsonl 落盘 → compact（base 归约态 bvec 段）→ snapshot_at →
// restore（bvec 解析+rebuild 归约）→ vectors 恢复 + search_vectors 命中；
// canonical 的向量段（含向量时出现——旧盘面 hash 不变）。
// ──────────────────────────────────────────────────────────────

///|
fn vp_unwrap_e(result : Result[Event, LoomError]) -> Unit {
  match result {
    Ok(_) => ()
    Err(err) => abort("vp op failed: \{err.code()}")
  }
}

///|
test "vector persistence: set→compact→snapshot→restore roundtrip + search" {
  let box = match create_box("vp-roundtrip", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  vp_unwrap_e(box.set_vector("emb1", [1.0, 0.0, 0.5]))
  vp_unwrap_e(box.set_vector("emb2", [0.0, 1.0, 0.5]))
  vp_unwrap_e(box.put_fact("repo", "anchor", "value"))
  assert_eq(box.vectors.length(), 2)
  // 盒方法检索：query 与 emb1 同向 → emb1 最高分
  let hits = match box.search_vectors([1.0, 0.0, 0.0], limit=1) {
    Ok(value) => value
    Err(err) => abort("search_vectors failed: \{err.code()}")
  }
  assert_eq(hits.length(), 1)
  assert_eq(hits[0].id, "emb1")
  // canonical 含向量段（stateHash 覆盖向量变更）
  let canonical_before = box.canonical()
  assert_true(canonical_before.contains("|vector|emb1|1,0,0.5"))
  // compact：向量归约进 base（bvec 段）
  let events = box.events()
  let cut = events[1].id // compact 切在 emb2——E3 保持可回溯（base 覆盖内的事件 snapshot_at 拒绝，设计语义）
  let _ = match box.compact(at=cut) {
    Ok(rep) => rep
    Err(err) => abort("compact failed: \{err.code()}")
  }
  assert_eq(box.vectors.length(), 2)
  let snapshot = match box.snapshot_at("E3") {
    Ok(value) => value
    Err(err) => abort("snapshot_at failed: \{err.code()}")
  }
  // 快照文本含 bvec 段（base 归约态的向量）与 vec 事件行
  assert_true(snapshot.content.contains("bvec|emb1|"))
  assert_true(snapshot.content.contains("vec|"))
  // restore：向量恢复 + 检索语义保持
  let restored = match snapshot.restore() {
    Ok(value) => value
    Err(err) => abort("restore failed: \{err.code()}")
  }
  assert_eq(restored.vectors.length(), 2)
  let hits_restored = match restored.search_vectors([0.0, 1.0, 0.0], limit=1) {
    Ok(value) => value
    Err(err) => abort("restore search failed: \{err.code()}")
  }
  assert_eq(hits_restored[0].id, "emb2")
  // roundtrip 锚：restore 盒快照文本与原快照逐字节一致
  let content2 = restored.snapshot()
  assert_true(content2 == snapshot.content)
}

///|
test "vector canonical: 旧盘面（无向量）canonical 不含向量段——stateHash 兼容" {
  let box = match create_box("vp-empty", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let _ = box.put_fact("repo", "only", "fact")
  let canonical = box.canonical()
  assert_false(canonical.contains("|vector|"))
  // set 后出现（含向量的事件集 hash 演进——部署级约束：向量能力全端升级）
  vp_unwrap_e(box.set_vector("v", [0.5, 0.5]))
  assert_true(box.canonical().contains("|vector|v|0.5,0.5"))
}
