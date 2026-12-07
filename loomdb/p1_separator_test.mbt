///|
// P1-11：复合键字段含内部保留分隔符 U+001F 时应被拒绝，避免键碰撞/导出错位。
test "writes reject internal unit separator in key fields" {
  let b = expect(@loomdb.create_box("p1-sep", agent_id="agent:a"))
  let sep = "\u{1f}"
  match b.put_fact("su" + sep + "bj", "p", "v") {
    Ok(_) => abort("expected InvalidKey for subject separator")
    Err(error) => assert_eq(error.code(), "E_INVALID_KEY")
  }
  match b.set_task("p1-sep", "f" + sep, "v") {
    Ok(_) => abort("expected InvalidKey for field separator")
    Err(error) => assert_eq(error.code(), "E_INVALID_KEY")
  }
  match b.set_policy("k" + sep, "v", true) {
    Ok(_) => abort("expected InvalidKey for policy key separator")
    Err(error) => assert_eq(error.code(), "E_INVALID_KEY")
  }
  match b.set_field_visibility("fi" + sep, "agent:a", false) {
    Ok(_) => abort("expected InvalidKey for visibility field separator")
    Err(error) => assert_eq(error.code(), "E_INVALID_KEY")
  }
}
