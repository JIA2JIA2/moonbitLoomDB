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
