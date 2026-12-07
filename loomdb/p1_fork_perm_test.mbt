///|
// P1-9：fork / merge 应遵守写权限；只读 agent 不能 fork/merge（避免只读→可写提权）。
test "fork and merge honor write permission" {
  let a = expect(@loomdb.create_box("p1-fork-perm", agent_id="agent:a"))
  let _ = expect(a.put_fact("s", "p", "v"))
  let _ = expect(a.set_permission("agent:a", "read"))
  match a.fork("p1-fork-child") {
    Ok(_) => abort("expected PermissionDenied on fork")
    Err(error) => assert_eq(error.code(), "E_PERMISSION_DENIED")
  }

  let c = expect(@loomdb.create_box("p1-fork-perm2", agent_id="agent:c"))
  let _ = expect(c.put_fact("s", "p", "v"))
  let _ = expect(c.set_permission("agent:c", "read"))
  let d = expect(@loomdb.create_box("p1-fork-perm2", agent_id="agent:d"))
  let _ = expect(d.put_fact("s", "p", "w"))
  match @loomdb.merge_to_box(c, d) {
    Ok(_) => abort("expected PermissionDenied on merge")
    Err(error) => assert_eq(error.code(), "E_PERMISSION_DENIED")
  }
}
