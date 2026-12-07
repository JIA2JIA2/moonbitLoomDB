///|
// P1-8c：timeline 对任务字段值按 agent 脱敏（敏感/不可见 → ***），其他字段正常。
test "timeline redacts sensitive task field values" {
  let b = expect(@loomdb.create_box("p1-tl", agent_id="agent:a"))
  let _ = expect(b.set_task("p1-tl", "status", "blocked"))
  let _ = expect(b.set_sensitive("status", true))
  let _ = expect(b.set_task("p1-tl", "owner", "alice"))
  let mut masked = false
  let mut plain = false
  for entry in b.timeline_for("agent:x") {
    if entry.summary == "set status=***" {
      masked = true
    }
    if entry.summary == "set owner=alice" {
      plain = true
    }
  }
  assert_true(masked)
  assert_true(plain)
}
