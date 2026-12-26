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

///|
// G7：脱敏策略——partial 首尾保留、hash 哈希化、full(缺省) 全遮。
test "G7 sensitive field redaction modes partial/full/hash" {
  let b = expect(@loomdb.create_box("g7-mode", agent_id="agent:a"))
  // partial：长串首尾各留 2 字符。
  let _ = expect(b.set_task("g7-mode", "email", "alice@example.com"))
  let _ = expect(b.set_sensitive("email", true))
  let _ = expect(b.set_sensitive_mode("email", "partial"))
  // hash：值变为 hash:<12hex>。
  let _ = expect(b.set_task("g7-mode", "token", "s3cr3t-value"))
  let _ = expect(b.set_sensitive("token", true))
  let _ = expect(b.set_sensitive_mode("token", "hash"))
  // full（缺省）：仍 ***，向后兼容。
  let _ = expect(b.set_task("g7-mode", "ssn", "123-45-6789"))
  let _ = expect(b.set_sensitive("ssn", true))
  let mut seen_partial = false
  let mut seen_hash = false
  let mut seen_full = false
  for entry in b.timeline_for("agent:b") {
    if entry.summary == "set email=al***om" {
      seen_partial = true
    }
    if entry.summary.has_prefix("set token=hash:") {
      seen_hash = true
    }
    if entry.summary == "set ssn=***" {
      seen_full = true
    }
  }
  assert_true(seen_partial)
  assert_true(seen_hash)
  assert_true(seen_full)
}

///|
// G7：按角色差异化——不可见 agent 恒全遮（即使字段配了 partial）；
// 敏感策略只作用于可见 agent。
test "G7 role-differentiated redaction: invisible agent always full" {
  let b = expect(@loomdb.create_box("g7-role", agent_id="owner"))
  let _ = expect(b.set_task("g7-role", "email", "alice@example.com"))
  let _ = expect(b.set_sensitive("email", true))
  let _ = expect(b.set_sensitive_mode("email", "partial"))
  // 对 stranger 隐藏 email 字段 → 恒 ***（不等同 partial）。
  let _ = expect(b.set_field_visibility("email", "stranger", false))
  let mut visible_partial = false
  let mut invisible_full = false
  for entry in b.timeline_for("owner") {
    if entry.summary == "set email=al***om" {
      visible_partial = true
    }
  }
  for entry in b.timeline_for("stranger") {
    if entry.summary == "set email=***" {
      invisible_full = true
    }
  }
  assert_true(visible_partial)
  assert_true(invisible_full)
}

///|
// G7：非法策略被拒；set_sensitive_mode 本身不改变 stateHash
// （sensitive 标志本身进 canonical，但脱敏策略是旁路表不进 canonical）。
test "G7 invalid mode rejected and stateHash unaffected" {
  let b = expect(@loomdb.create_box("g7-inv", agent_id="agent:a"))
  let _ = expect(b.set_task("g7-inv", "email", "alice@example.com"))
  let _ = expect(b.set_sensitive("email", true))
  let before = b.state_hash()
  // 非法 mode → Err(InvalidAccess)，且不产生事件、不改 stateHash。
  match b.set_sensitive_mode("email", "steal") {
    Err(_) => ()
    Ok(_) => assert_true(false)
  }
  assert_eq(b.state_hash(), before)
  // 设置合法 partial 后 stateHash 仍逐字节不变（脱敏策略旁路性质）。
  let _ = expect(b.set_sensitive_mode("email", "partial"))
  assert_eq(b.state_hash(), before)
}
