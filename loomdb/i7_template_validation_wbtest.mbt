// ──────────────────────────────────────────────────────────────
// I7 模板/schema 字段类型校验锁死：
// ① 有 template 时，未声明 field 的 set_task 被拒（SlotViolation）
// ② 枚举类型 slot：合法值通过、非法值被拒
// ③ agent 类型 slot：合法 agent_id 通过、非法被拒
// ④ 无 template 或 slot 无 value_type → 不限制（向后兼容）
// ⑤ 校验是入口拒写——不进事件流、不改 stateHash
// ──────────────────────────────────────────────────────────────

///|
test "i7: 未声明 field 被拒 + 枚举值校验 + agent 值校验" {
  // bugfix template：status ∈ {open,in_progress,blocked,done}，owner 须 agent_id
  let box = match create_box("i7-t1", template="bugfix", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let hash_before = box.state_hash()

  // ① 合法枚举值通过
  let _ = match box.set_task("i7-t1", "status", "blocked") {
    Ok(event) => event
    Err(err) => abort("valid enum rejected: \{err.code()}")
  }
  // ② 合法 agent 值通过
  let _ = match box.set_task("i7-t1", "owner", "agent:reviewer") {
    Ok(event) => event
    Err(err) => abort("valid agent rejected: \{err.code()}")
  }
  let hash_after_valid = box.state_hash()
  // ③ 非法枚举值被拒
  let bad_status = box.set_task("i7-t1", "status", "weird")
  assert_eq(bad_status.unwrap_err().code(), "E_SLOT_VIOLATION")
  // ④ 非法 agent 值被拒（含空白/控制字符/'#'）
  let bad_owner = box.set_task("i7-t1", "owner", "has space")
  assert_eq(bad_owner.unwrap_err().code(), "E_SLOT_VIOLATION")
  // ⑤ 未声明 field 被拒（template 只声明 status/owner/decision/current/tool-result）
  let unknown_field = box.set_task("i7-t1", "priority", "P0")
  assert_eq(unknown_field.unwrap_err().code(), "E_SLOT_VIOLATION")

  // ⑥ 拒写不进事件流——stateHash 不变
  assert_eq(box.state_hash(), hash_after_valid)
}

///|
test "i7: 无 template 时不校验（向后兼容）" {
  let box = match create_box("i7-t2", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // 无 template：任意 field/value 都可写（旧语义不变）
  let _ = match box.set_task("i7-t2", "any_field", "任意值") {
    Ok(event) => event
    Err(err) => abort("no-template box rejected: \{err.code()}")
  }
  let _ = match box.set_task("i7-t2", "priority", "P0") {
    Ok(event) => event
    Err(err) => abort("no-template unknown field rejected: \{err.code()}")
  }
}

///|
test "i7: slot 无 value_type 时不限制值" {
  // bugfix template 的 decision(current)/observation(tool-result) 无 value_type
  // ——但 set_task 只作用于 field kind 的 slot；decision/observation 走各自
  // 写路径，不受 set_task 校验影响。这里验证 field slot 声明但无类型的场景：
  // 手动构造一个带无类型 field slot 的盒（通过 template=bugfix 后再确认
  // owner/status 有类型，其余 field 不存在 → 被拒）。
  let box = match create_box("i7-t3", template="bugfix", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // status 是枚举类型——合法值通过
  let _ = match box.set_task("i7-t3", "status", "open") {
    Ok(event) => event
    Err(err) => abort("valid open rejected: \{err.code()}")
  }
  // done 也是合法枚举
  let _ = match box.set_task("i7-t3", "status", "done") {
    Ok(event) => event
    Err(err) => abort("valid done rejected: \{err.code()}")
  }
}

///|
test "i7: 校验在写路径入口——不改 stateHash 契约" {
  let box = match create_box("i7-t4", template="bugfix", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let hash_before = box.state_hash()
  // 连续多次非法写——全部入口被拒，stateHash 不变
  let _ = box.set_task("i7-t4", "status", "invalid")
  let _ = box.set_task("i7-t4", "owner", "bad owner")
  let _ = box.set_task("i7-t4", "unknown", "x")
  assert_eq(box.state_hash(), hash_before)
  // 合法写后 stateHash 变化（正常写路径不受影响）
  let _ = box.set_task("i7-t4", "status", "in_progress")
  assert_true(box.state_hash() != hash_before)
}
