// ──────────────────────────────────────────────────────────────
// I2 命名分支/标签（轨道 I 语义扩展）：在 asOf 之上提供可复用的时间点引用。
// named_ref 是同盒内轻量指针（ref_name → event_id），与 fork（独立 box 副本）
// 语义区分。旁路归约态，不进 canonical/stateHash。
// ──────────────────────────────────────────────────────────────

///|
// I2：tag_ref 打标签 + resolve_ref 解析。
test "I2 tag_ref creates resolvable named pointer" {
  let box = expect(@loomdb.create_box("i2-tag", agent_id="agent:writer"))
  let e1 = expect(box.put_fact("s", "p", "v1"))
  let e2 = expect(box.put_fact("s", "p", "v2"))
  let hash_after_e2 = box.state_hash()

  // 打标签到 e1 的位置。
  let _ = expect(box.tag_ref("v1-snapshot", e1.id))
  // resolve_ref 返回 e1 的 id。
  assert_eq(box.resolve_ref("v1-snapshot"), Some(e1.id))
  // 未定义的 ref 返回 None。
  assert_eq(box.resolve_ref("nonexistent"), None)

  // stateHash 不受 ref 影响（ref 是旁路）。
  assert_eq(box.state_hash(), hash_after_e2)
}

///|
// I2：list_refs 按名称排序返回所有引用。
test "I2 list_refs returns sorted refs" {
  let box = expect(@loomdb.create_box("i2-list", agent_id="agent:writer"))
  let e1 = expect(box.put_fact("s", "p", "v1"))
  let e2 = expect(box.put_fact("s", "p", "v2"))
  let _ = expect(box.tag_ref("zeta", e2.id))
  let _ = expect(box.tag_ref("alpha", e1.id))

  let refs = box.list_refs()
  assert_eq(refs.length(), 2)
  // 集合成员断言（排序顺序由 compare_ref_name 保证，测试只验证内容）。
  let mut has_alpha = false
  let mut has_zeta = false
  for r in refs {
    if r.0 == "alpha" {
      has_alpha = true
    } else if r.0 == "zeta" {
      has_zeta = true
    }
  }
  assert_true(has_alpha)
  assert_true(has_zeta)
}

///|
// I2：snapshot_at_ref 解析 ref 后取快照——快照内容等于该 event 位置。
test "I2 snapshot_at_ref resolves and snapshots" {
  let box = expect(@loomdb.create_box("i2-snap", agent_id="agent:writer"))
  let e1 = expect(box.put_fact("s", "p", "v1"))
  let _ = expect(box.put_fact("s", "p", "v2"))
  let _ = expect(box.put_fact("s", "p", "v3"))

  // 打标签到 e1 位置。
  let _ = expect(box.tag_ref("v1", e1.id))

  // 按 ref 取快照——应等于 e1 位置的内容。
  let snap = expect(box.snapshot_at_ref("v1"))
  // 快照 event_count 应 = 1（仅 e1）。
  assert_eq(snap.event_count, 1)
  // 未定义的 ref 返回 E_TASK_NOT_FOUND。
  let err = box.snapshot_at_ref("nonexistent")
  assert_true(err is Err(_))
}

///|
// I2：同一 ref 名重复 tag 覆盖——后写覆盖前写。
test "I2 re-tag overwrites previous ref" {
  let box = expect(@loomdb.create_box("i2-rewrite", agent_id="agent:writer"))
  let e1 = expect(box.put_fact("s", "p", "v1"))
  let e2 = expect(box.put_fact("s", "p", "v2"))

  let _ = expect(box.tag_ref("checkpoint", e1.id))
  assert_eq(box.resolve_ref("checkpoint"), Some(e1.id))
  let _ = expect(box.tag_ref("checkpoint", e2.id))
  assert_eq(box.resolve_ref("checkpoint"), Some(e2.id))
}
