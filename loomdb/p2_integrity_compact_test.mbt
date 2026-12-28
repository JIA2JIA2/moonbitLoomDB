///|
// P2-f：seal 后 compact，verify_integrity 仍应通过（基座前缀事件不可再逐条校验，
// 但不应因缺失而误判为篡改）。
test "verify_integrity survives compact" {
  let b = expect(@loomdb.create_box("p2-seal-cp", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let _ = expect(b.put_fact("s2", "p2", "v2"))
  let _ = expect(b.seal_integrity())
  assert_true(b.verify_integrity().ok)
  let _ = expect(b.compact())
  assert_true(b.verify_integrity().ok)
}

///|
// G8：base 段完整性校验——compact 后用 CompactReport.state_hash 作锚，
// verify_base 通过；篡改 base 归约态（追加新事实改变 stateHash）后判伪。
test "G8 verify_base detects base tampering" {
  let b = expect(@loomdb.create_box("g8-base", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let _ = expect(b.put_fact("s2", "p2", "v2"))
  let report = expect(b.compact())
  // compact 返回的 state_hash 即 base 段归约态的锚。
  let anchor = report.state_hash
  let ok = b.verify_base(anchor)
  assert_true(ok.ok)
  assert_eq(ok.checked, 1)
  // base 未被碰时，重开同锚仍通过。
  assert_true(b.verify_base(anchor).ok)
  // 篡改：向 base 归约态再写一个事实 → stateHash 漂移 → verify_base 判伪。
  let _ = expect(b.put_fact("evil", "tampered", "true"))
  let after = b.verify_base(anchor)
  assert_false(after.ok)
  // 期望/实际哈希都应返回（便于定位）。
  assert_true(after.expected_hash is Some(_))
  assert_true(after.actual_hash is Some(_))
}

///|
// G8：verify_base 不改变 stateHash 契约（纯校验函数）。
test "G8 verify_base is read-only" {
  let b = expect(@loomdb.create_box("g8-ro", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let report = expect(b.compact())
  let before = b.state_hash()
  let _ = b.verify_base(report.state_hash)
  assert_eq(b.state_hash(), before)
}
