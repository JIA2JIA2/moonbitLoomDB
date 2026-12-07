///|
// P1-8：context 的 status 也须遵守字段可见性/敏感字段脱敏。
test "context masks hidden or sensitive status" {
  let b = expect(@loomdb.create_box("p1-status", agent_id="agent:a"))
  let _ = expect(b.set_task("p1-status", "status", "blocked"))
  let c0 = expect(b.context("agent:a", "p1-status"))
  assert_eq(c0.status, "blocked")
  let _ = expect(b.set_field_visibility("status", "agent:x", false))
  let c1 = expect(b.context("agent:x", "p1-status"))
  assert_eq(c1.status, "")
  let _ = expect(b.set_sensitive("status", true))
  let c2 = expect(b.context("agent:y", "p1-status"))
  assert_eq(c2.status, "***")
}
